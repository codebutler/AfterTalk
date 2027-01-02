// AppleTalkRouter.swift
// AppleTalkRouter
//
// The router's state, start and stop, and its ports. What it does with packets is in the extensions beside this file:
// - DDP Forwarder (Inside AppleTalk 2nd Ed., Ch. 4 & Ch. 5 Fig. 5-7)
// - RTMP Engine (Ch. 5): routing table, 10s split-horizon broadcasts, requests, 20s aging, seed/non-seed/soft-seed
// - ZIP Engine (Ch. 8): ZIT, GetNetInfo, ZIP Query/Reply/ExtendedReply, ATP GetMyZone/GetZoneList/GetLocalZones
// - NBP Router (Ch. 7 & Ch. 8): BrRq -> FwdReq / zone-multicast LkUp preserving requestor address
// - AEP Echoer (Ch. 4): socket 4 echo replies
// - Live actor-safe snapshots for CLI and Platinum GUI

import Foundation
import Logging
public import AppleTalkCore

let routerLogger = Logger(label: "com.codebutler.aftertalk.router")

/// Built-in Phase 2 AppleTalk Internet Router bridging EtherTalk, UDP Ethernet (QEMU),
/// LToUDP, TashTalk, ARAP, P2P, and AURP ports.
public actor AppleTalkRouter {
    struct ActivePort {
        let port: any RouterPort
        let packetQueue: PacketQueue
        var address: AppleTalkAddress
        var networkRange: AppleTalkNetworkRange?
        var isSeeded: Bool
        /// `true` when this `.nonSeed` or `.softSeed` port learned its cable range from an
        /// existing seed router on the wire via RTMP Data or ZIP `GetNetInfoReply` rather than
        /// seeding its own fallback range (*Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-16–5-18).
        var joinedExistingRouter: Bool = false
        /// `true` while this port has an outstanding ZIP `GetNetInfo` bootstrap request in flight
        /// (`lampmerchant/tashrouter #6`: ignore unsolicited `GetNetInfoReply` broadcasts at all other times).
        var pendingGetNetInfoRequest: Bool = false
        /// `true` once a non-seed/soft-seed extended port has learned its authoritative default zone
        /// via ZIP `GetNetInfo` rather than guessing from ZIP `Query` order (`tashrouter #6`).
        var learnedDefaultZoneFromGNI: Bool = false
        var policy: PortForwardingPolicy
        var rxPackets: UInt64 = 0
        var txPackets: UInt64 = 0
        var forwardedPackets: UInt64 = 0
        var droppedPackets: UInt64 = 0
        var localDeliveredPackets: UInt64 = 0

        /// This router's address on the port's cable, with `socket`.
        func address(socket: UInt8) -> AppleTalkAddress {
            AppleTalkAddress(network: address.network, node: address.node, socket: socket)
        }
    }

    /// Bounded queue with one consumer between a port and the forwarder, so datagrams are handled
    /// in the order they arrived and a flood cannot pile up tasks.
    struct PacketQueue {
        let continuation: AsyncStream<IncomingRouterPacket>.Continuation
        let consumer: Task<Void, Never>

        func stop() {
            continuation.finish()
            consumer.cancel()
        }
    }

    private func makePacketQueue() -> PacketQueue {
        let (stream, continuation) = AsyncStream.makeStream(
            of: IncomingRouterPacket.self,
            bufferingPolicy: .bufferingOldest(RouterPortLimits.receiveQueue)
        )
        let consumer = Task { [weak self] in
            for await packet in stream {
                guard let self else { return }
                await self.handleIncomingPacket(packet)
            }
        }
        return PacketQueue(continuation: continuation, consumer: consumer)
    }

    public let config: AppleTalkRouterConfig
    private let injectedPorts: [any RouterPort]?

    var activePorts: [String: ActivePort] = [:]
    var portOrder: [String] = []
    var routingTable = RoutingTable()
    var zit = ZoneInformationTable()
    /// Unanswered ZIP Queries by network, with the port they went out on and the router asked
    /// (`nil` when broadcast). Only these may change the ZIT.
    var pendingZIPQueries: [UInt16: (portID: String, router: AppleTalkAddress?)] = [:]
    /// Networks learned from RTMP that AURP peers hear about as soon as their zones are known.
    var unannouncedNetworks: Set<UInt16> = []

    /// One route that an exterior peer offers, with the zones it gave for it.
    struct ExteriorReport: Equatable {
        let route: AURPRouteTuple
        var zones: [String]?
    }

    /// What each exterior port's peer offers now, by port and first network number, whether or not
    /// the routing table uses it. See ``restoreExteriorRoutes()``.
    var exteriorReports: [String: [UInt16: ExteriorReport]] = [:]
    /// Why some ports can't reach their peers, by port.
    var portProblems: [String: String] = [:]
    /// What each exterior port's peer may still ask this router for.
    var answerAllowances: [String: AnswerAllowance] = [:]
    /// The last range each port was refused, so that a repeated one is logged once.
    private var refusedRanges: [String: AppleTalkNetworkRange] = [:]

    var isRunning = false
    var startedAt: Date?

    var totalForwarded: UInt64 = 0
    var totalDropped: UInt64 = 0
    var totalLocalDelivered: UInt64 = 0
    var hopLimitDrops: UInt64 = 0
    var noRouteDrops: UInt64 = 0
    var checksumDrops: UInt64 = 0
    var bogusSourceDrops: UInt64 = 0
    /// What the firewall blocked, also counted in `totalDropped`.
    var firewallDrops: UInt64 = 0
    let firewall = PacketFirewall()
    let firewallLog: PacketFirewallLog
    /// Bounded per-router tracker of unicast `(source -> destination)` flows forwarded across
    /// distinct router ports (also mirrored into ``AppleTalkInterfaceTrafficRegistry/shared``
    /// for live Network Map cross-fabric `Node A -> Node B` packet pulses).
    let routedFlowTracker = AppleTalkTrafficTracker()

    private var rtmpBroadcastTask: Task<Void, Never>?
    private var rtmpValidityTask: Task<Void, Never>?
    private var zipQueryTask: Task<Void, Never>?
    var softSeedTasks: [String: Task<Void, Never>] = [:]
    var nonSeedBootstrapTasks: [String: Task<Void, Never>] = [:]

    /// Create a router from `AppleTalkRouterConfig` (spawns live EtherTalk/UDP Ethernet/LToUDP/TashTalk/AURP ports on `start()`),
    /// or inject custom `RouterPort` instances for deterministic in-memory multi-port testing.
    public init(
        config: AppleTalkRouterConfig, ports: [any RouterPort]? = nil, firewallLog: PacketFirewallLog = .shared
    ) {
        self.config = config
        self.firewallLog = firewallLog
        self.injectedPorts = ports
    }

    // MARK: - Lifecycle

    private var lifecycleGeneration: UInt64 = 0
    /// Per-port monotonic generation incremented synchronously on every `detachPort(id:)`,
    /// preventing a concurrent `attachPort` suspended at `port.open(...)` from registering
    /// a zombie port after `detachPort(id:)` has already returned.
    private var portDetachGenerations: [String: UInt64] = [:]

    public func start() async throws {
        guard !isRunning else { return }
        try config.validate()
        let portsToOpen = try injectedPorts ?? makeDefaultPorts(from: config.ports)

        isRunning = true
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        startedAt = Date()
        clearTables()

        do {
            for port in portsToOpen {
                guard isCurrent(generation), try await openAtStart(port, generation: generation) else { return }
            }
        } catch {
            if lifecycleGeneration == generation {
                await stop()
            }
            throw error
        }

        for portID in portOrder {
            guard isCurrent(generation) else { return }
            await startSeeding(portID: portID, generation: generation)
        }

        guard isCurrent(generation) else { return }
        // Broadcast initial RTMP Data immediately on seeded ports so stations learn routes right away
        await broadcastRTMPDataAllPorts()
        guard isCurrent(generation) else { return }
        startPeriodicTimers()

        routerLogger.info("AppleTalkRouter started with \(portOrder.count) port(s)")
    }

    /// Whether the router still runs since the start that `generation` stands for. Ask again after each `await`.
    func isCurrent(_ generation: UInt64) -> Bool {
        isRunning && lifecycleGeneration == generation
    }

    private func clearTables() {
        activePorts.removeAll()
        portOrder.removeAll()
        routingTable = RoutingTable()
        zit = ZoneInformationTable()
        pendingZIPQueries.removeAll()
        unannouncedNetworks.removeAll()
        refusedRanges.removeAll()
        portProblems.removeAll()
    }

    /// Opens one of the ports the router starts with.
    /// - Returns: False if the router was stopped in the meantime.
    private func openAtStart(_ port: any RouterPort, generation: UInt64) async throws -> Bool {
        let packetQueue = makePacketQueue()
        var isRegistered = false
        defer {
            if !isRegistered { packetQueue.stop() }
        }
        let address = try await open(port, packetQueue: packetQueue)
        guard isCurrent(generation) else {
            await port.close()
            return false
        }

        let active = makeActivePort(port, packetQueue: packetQueue, address: address)
        activePorts[port.id] = active
        isRegistered = true
        portOrder.append(port.id)
        // A peer whose port opened earlier already has its routing table and only learns of
        // later changes from an update (RFC 1504, Routing Information Update packets).
        await announceCable(of: active)
        return true
    }

    /// Opens `port` so that its packets go to `packetQueue` and its peer's routes to this router.
    private func open(_ port: any RouterPort, packetQueue: PacketQueue) async throws -> AppleTalkAddress {
        try await port.open(
            onPacket: { [continuation = packetQueue.continuation] packet in
                continuation.yield(packet)
            },
            onExteriorEvent: { [weak self] event in
                await self?.handleExteriorEvent(event)
            },
            exportRoutesAndZones: { [weak self] in
                guard let self else { return ([], [:]) }
                return await self.exportRoutesAndZones(
                    forDestinationPort: port.id,
                    fallbackKind: port.config.kind,
                    fallbackPolicy: port.config.forwardingPolicy
                )
            }
        )
    }

    /// The state of a port that was just opened. A seed port gets its cable and zones here.
    private func makeActivePort(
        _ port: any RouterPort, packetQueue: PacketQueue, address: AppleTalkAddress
    ) -> ActivePort {
        // A tunnel's peer may have sent its routes before `open` returned.
        let alreadyLearnedExterior = port.config.kind.isExterior
            && routingTable.entries.contains { $0.portID == port.id }
        var active = ActivePort(
            port: port,
            packetQueue: packetQueue,
            address: address,
            networkRange: nil,
            isSeeded: alreadyLearnedExterior,
            policy: port.config.forwardingPolicy
        )
        if !port.config.kind.isExterior && port.config.seedMode == .seed,
           let range = port.config.networkRange,
           connectCable(range, portID: port.id, isExtended: port.isExtended) {
            active.networkRange = range
            active.isSeeded = true
            zit.setCompleteZones(
                for: range,
                zones: port.config.seedZones,
                defaultZone: port.config.effectiveDefaultZone
            )
        }
        return active
    }

    /// Tells the peers outside about the cable of a port that was just opened, if it has one.
    private func announceCable(of active: ActivePort) async {
        guard active.isSeeded, let range = active.networkRange else { return }
        await pushExteriorLocalSegmentUpdate(
            for: range,
            portID: active.port.id,
            isExtended: active.port.isExtended,
            eventCode: .netAdded
        )
    }

    public func stop() async {
        lifecycleGeneration &+= 1
        isRunning = false
        startedAt = nil

        rtmpBroadcastTask?.cancel()
        rtmpBroadcastTask = nil
        rtmpValidityTask?.cancel()
        rtmpValidityTask = nil
        zipQueryTask?.cancel()
        zipQueryTask = nil

        for task in softSeedTasks.values {
            task.cancel()
        }
        softSeedTasks.removeAll()
        for task in nonSeedBootstrapTasks.values {
            task.cancel()
        }
        nonSeedBootstrapTasks.removeAll()

        for active in activePorts.values {
            active.packetQueue.stop()
        }
        let portsToClose = portOrder.compactMap { activePorts[$0]?.port }
        activePorts.removeAll()
        portOrder.removeAll()

        for port in portsToClose {
            await port.close()
        }
        routerLogger.info("AppleTalkRouter stopped")
    }

    // MARK: - Dynamic Hot-Plug Ports (P2P Trusted Peers & Runtime Bridging)

    /// Dynamically attach and open a `RouterPort` while the router is running
    /// (used for `P2PRouterPort` as Trusted Peers come online without restarting local LAN ports).
    ///
    /// - Parameter onlyIfFree: Throw, and change nothing, if a port with this ID exists or its network
    ///   range is taken, after waiting for a probe that decides that. Otherwise it replaces that port, and gets no route for a range that another
    ///   cable has.
    public func attachPort(_ port: any RouterPort, onlyIfFree: Bool = false) async throws {
        guard isRunning else {
            throw RouterConfigError.invalidPortSpec("Router is not running")
        }
        let generation = lifecycleGeneration
        if onlyIfFree { try await waitUntilFree(port, generation: generation) }
        if activePorts[port.id] != nil {
            await detachPort(id: port.id)
        }
        guard isCurrent(generation) else {
            throw RouterConfigError.invalidPortSpec("Router stopped during port attach")
        }
        let detachGeneration = portDetachGenerations[port.id] ?? 0

        let packetQueue = makePacketQueue()
        var isRegistered = false
        defer {
            if !isRegistered { packetQueue.stop() }
        }
        let address = try await open(port, packetQueue: packetQueue)
        do {
            try checkIsAttaching(port, generation: generation, detachGeneration: detachGeneration)
            // Checked again, because `open` suspends. Nothing suspends from here until the port has its route.
            if onlyIfFree { try checkIsFree(port) }
            // If another attachPort for the same ID completed while we were suspended, replace it cleanly.
            if activePorts[port.id] != nil {
                let beforeReplace = portDetachGenerations[port.id] ?? 0
                await detachPort(id: port.id)
                try checkIsAttaching(port, generation: generation, detachGeneration: beforeReplace &+ 1)
            }
        } catch {
            await port.close()
            throw error
        }

        let active = makeActivePort(port, packetQueue: packetQueue, address: address)
        activePorts[port.id] = active
        isRegistered = true
        if !portOrder.contains(port.id) {
            portOrder.append(port.id)
        }
        await announceCable(of: active)
        await broadcastRTMPDataAllPorts()
        routerLogger.info("Hot-plugged router port '\(port.id)' (\(port.config.kind.rawValue))")
    }

    /// Throws if the router was stopped, or `port` detached, since the two generations were read.
    private func checkIsAttaching(
        _ port: any RouterPort, generation: UInt64, detachGeneration: UInt64
    ) throws {
        guard isCurrent(generation), (portDetachGenerations[port.id] ?? 0) == detachGeneration else {
            throw RouterConfigError.invalidPortSpec("Router stopped or port detached during attach")
        }
    }

    /// Waits for what decides whether another port uses the networks of `port`, and throws if one does.
    private func waitUntilFree(_ port: any RouterPort, generation: UInt64) async throws {
        let detachGeneration = portDetachGenerations[port.id] ?? 0
        await waitForProbes(overlapping: port)
        // A tunnel may lead to the same network, which is known only when its peer has answered.
        for active in Array(activePorts.values) { await active.port.waitForFirstRoutes() }
        try checkIsAttaching(port, generation: generation, detachGeneration: detachGeneration)
        try checkIsFree(port)
    }

    /// Throws if `port` exists already, or if its range overlaps a known route or the range that another
    /// port will use when its probe finds no router (ranges of two networks must not overlap, Inside
    /// AppleTalk, 2nd Ed., Ch. 5 p. 5-25).
    private func checkIsFree(_ port: any RouterPort) throws {
        guard activePorts[port.id] == nil else { throw RouterConfigError.duplicatePortID(port.id) }
        guard let range = port.config.networkRange else { return }
        let routed = routingTable.entries.first {
            !$0.state.isBad && RoutingTable.rangesOverlap($0.networkRange, range)
        }?.portID
        if let other = routed ?? portsPlanning(range).first { throw RouterConfigError.overlappingRanges(port.id, other) }
    }

    /// The ports that have no network yet and will use one that overlaps `range` if they find no router.
    private func portsPlanning(_ range: AppleTalkNetworkRange) -> [String] {
        activePorts.values.filter { other in
            let config = other.port.config
            return !config.kind.isExterior && !other.isSeeded && config.seedMode != .nonSeed
                && config.networkRange.map { RoutingTable.rangesOverlap($0, range) } == true
        }.map(\.port.id)
    }

    /// Waits until each port that may want the range of `port` has its network. A router on its cable can
    /// give it another one, and then the range is free.
    private func waitForProbes(overlapping port: any RouterPort) async {
        guard let range = port.config.networkRange else { return }
        for probe in portsPlanning(range).compactMap({ softSeedTasks[$0] }) { await probe.value }
    }

    /// Dynamically detach and close a port, withdrawing its routes/zones and notifying peers.
    public func detachPort(id portID: String) async {
        // Bump synchronously before any `await` so any concurrent `attachPort` suspended
        // in `port.open(...)` aborts instead of inserting a zombie port after detach returns.
        portDetachGenerations[portID, default: 0] &+= 1
        softSeedTasks[portID]?.cancel()
        softSeedTasks.removeValue(forKey: portID)
        nonSeedBootstrapTasks[portID]?.cancel()
        nonSeedBootstrapTasks.removeValue(forKey: portID)

        let removedEntries = routingTable.entries.filter { $0.portID == portID }
        let removed = routingTable.removeRoutes(forPort: portID)
        for range in removed {
            zit.removeNetwork(range)
        }
        exteriorReports.removeValue(forKey: portID)
        portProblems.removeValue(forKey: portID)
        answerAllowances.removeValue(forKey: portID)
        if !removed.isEmpty { restoreExteriorRoutes() }

        let removedActive = activePorts.removeValue(forKey: portID)
        removedActive?.packetQueue.stop()
        let port = removedActive?.port
        let sourcePortIsExterior = removedActive?.port.config.kind.isExterior ?? false
        portOrder.removeAll { $0 == portID }

        if let port {
            await port.close()
        }
        if !removedEntries.isEmpty {
            await pushExteriorDeletion(for: removedEntries, sourcePortIsExterior: sourcePortIsExterior)
            await broadcastRTMPDataAllPorts()
        }
        routerLogger.info("Detached router port '\(portID)' (withdrew \(removed.count) route(s))")
    }

    /// Update a port's wire-level forwarding and zone-export policy live without disconnecting it.
    public func updatePortPolicy(id portID: String, policy: PortForwardingPolicy) async {
        guard var active = activePorts[portID] else { return }
        active.policy = policy
        activePorts[portID] = active
    }

    /// Returns all AppleTalk network ranges currently claimed by this router
    /// (used by P2P Network Number Remapping to pick collision-free alias ranges,
    /// `docs/P2P_PROTOCOL.md` §7.1).
    ///
    /// Includes both active routing table entries (optionally excluding `excludingPortID`'s
    /// own previous remappings so subsequent `routesSync` updates preserve sticky aliases)
    /// and any configured local `.seed`/`.softSeed` port cable ranges that have not finished
    /// probing yet, preventing an exterior peer from claiming a local port's fallback range
    /// as an identity mapping during `.softSeed` startup.
    public func usedNetworkRanges(excludingPortID: String? = nil) -> [AppleTalkNetworkRange] {
        var ranges: [AppleTalkNetworkRange] = []
        for entry in routingTable.entries {
            if let excludingPortID, entry.portID == excludingPortID {
                continue
            }
            ranges.append(entry.networkRange)
        }
        for active in activePorts.values where !active.port.config.kind.isExterior {
            if let excludingPortID, active.port.id == excludingPortID {
                continue
            }
            if active.port.config.seedMode != .nonSeed,
               let configured = active.port.config.networkRange,
               !ranges.contains(configured) {
                ranges.append(configured)
            }
        }
        return ranges
    }

    /// Returns a point-in-time snapshot of unicast `(source -> destination)` DDP flows
    /// forwarded across distinct ports by this router instance.
    public func routedFlowSnapshot() -> AppleTalkTrafficSnapshot {
        routedFlowTracker.snapshot()
    }

    // MARK: - Default Port Construction

    private func makeDefaultPorts(from configs: [RouterPortConfig]) throws -> [any RouterPort] {
        var ports: [any RouterPort] = []
        for cfg in configs {
            switch cfg.kind {
            case .etherTalk:
                ports.append(EtherTalkRouterPort(
                    config: cfg,
                    phase1TransitionEnabled: cfg.phase1TransitionEnabled || config.phase1TransitionRouting
                ))
            case .udpEthernet:
                ports.append(UDPEthernetRouterPort(
                    config: cfg,
                    phase1TransitionEnabled: cfg.phase1TransitionEnabled || config.phase1TransitionRouting
                ))
            case .ltoUDP:
                #if os(WASI)
                throw AppleTalkIOError.rawDevicesUnavailable
                #else
                ports.append(LToUDPRouterPort(config: cfg))
                #endif
            case .tashTalk:
                ports.append(TashTalkRouterPort(config: cfg))
            case .aurp:
                ports.append(AURPRouterPort(config: cfg, passiveOnly: cfg.passiveOnly))
            case .p2p, .arap:
                // P2P and ARAP ports are attached dynamically via attachPort(_:) or injected.
                break
            }
        }
        return ports
    }

    // MARK: - Periodic Timers (RTMP 10s, Validity 20s, ZIP Query 10s)

    private func startPeriodicTimers() {
        let broadcastInterval = config.rtmpBroadcastInterval
        rtmpBroadcastTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: broadcastInterval)
                guard !Task.isCancelled, let self else { break }
                await self.broadcastRTMPDataAllPorts()
            }
        }

        let validityInterval = config.rtmpValidityInterval
        rtmpValidityTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: validityInterval)
                guard !Task.isCancelled, let self else { break }
                await self.performValidityAging()
            }
        }

        let zipInterval = config.zipQueryInterval
        zipQueryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: zipInterval)
                guard !Task.isCancelled, let self else { break }
                await self.sendPendingZIPQueries()
            }
        }
    }

    // MARK: - Cable Ranges

    /// Whether a cable may have this range: network 0 means "unknown" and 0xFF00 to 0xFFFE is the
    /// startup range (Inside AppleTalk Ch. 4 p. 4-6 & Ch. 5 p. 5-24), so a crafted packet cannot
    /// seed them.
    static func isAssignableRange(_ range: AppleTalkNetworkRange) -> Bool {
        range.start >= 1 && range.start <= range.end && range.end <= 0xFEFF
    }

    /// Makes `range`, configured or learned from another router, the directly connected cable of
    /// `portID`. Learned routes that it replaces go, with their zones.
    ///
    /// This does not suspend, so that two packets that teach the same port cannot interleave.
    /// - Returns: False, with nothing changed, if another port's cable overlaps the range.
    func connectCable(_ range: AppleTalkNetworkRange, portID: String, isExtended: Bool) -> Bool {
        if let other = routingTable.directRoute(overlapping: range, exceptPort: portID) {
            if refusedRanges.updateValue(range, forKey: portID) != range {
                routerLogger.error("Port '\(portID)' cannot use networks \(range.start)-\(range.end): port '\(other.portID)' has \(other.networkRange.start)-\(other.networkRange.end). Are both on the same cable?")
            }
            return false
        }
        refusedRanges.removeValue(forKey: portID)
        let before = routingTable.entries
        let removed = Set(routingTable.addDirectlyConnected(range: range, portID: portID, isExtended: isExtended).removed)
        for old in removed where old != range {
            zit.removeNetwork(old)
        }
        zit.ensureNetwork(range)
        let withdrawn = before.filter { entry in
            removed.contains(entry.networkRange) && entry.networkRange != range
                && activePorts[entry.portID]?.port.config.kind.isExterior == false
        }
        if !withdrawn.isEmpty {
            Task { await self.pushExteriorDeletion(for: withdrawn, sourcePortIsExterior: false) }
        }
        return true
    }
}
