// AppleTalkRouter.swift
// AppleTalkRouter
//
// Built-in Phase 2 AppleTalk Internet Router actor implementing:
// - DDP Forwarder (Inside AppleTalk 2nd Ed., Ch. 4 & Ch. 5 Fig. 5-7)
// - RTMP Engine (Ch. 5): routing table, 10s split-horizon broadcasts, requests, 20s aging, seed/non-seed/soft-seed
// - ZIP Engine (Ch. 8): ZIT, GetNetInfo, ZIP Query/Reply/ExtendedReply, ATP GetMyZone/GetZoneList/GetLocalZones
// - NBP Router (Ch. 7 & Ch. 8): BrRq -> FwdReq / zone-multicast LkUp preserving requestor address
// - AEP Echoer (Ch. 4): socket 4 echo replies
// - Live actor-safe snapshots for CLI and Platinum GUI

import Foundation
import Logging
public import AppleTalkCore

private let routerLogger = Logger(label: "com.codebutler.aftertalk.router")

/// Built-in Phase 2 AppleTalk Internet Router bridging EtherTalk, UDP Ethernet (QEMU),
/// LToUDP, TashTalk, ARAP, P2P, and AURP ports.
public actor AppleTalkRouter {
    private struct ActivePort {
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
    }

    /// Bounded queue with one consumer between a port and the forwarder, so datagrams are handled
    /// in the order they arrived and a flood cannot pile up tasks.
    private struct PacketQueue {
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

    private var activePorts: [String: ActivePort] = [:]
    private var portOrder: [String] = []
    private var routingTable = RoutingTable()
    private var zit = ZoneInformationTable()
    /// Unanswered ZIP Queries by network, with the port they went out on and the router asked
    /// (`nil` when broadcast). Only these may change the ZIT.
    private var pendingZIPQueries: [UInt16: (portID: String, router: AppleTalkAddress?)] = [:]
    /// Networks learned from RTMP that AURP peers hear about as soon as their zones are known.
    private var unannouncedNetworks: Set<UInt16> = []

    /// One route that an exterior peer offers, with the zones it gave for it.
    private struct ExteriorReport: Equatable {
        let route: AURPRouteTuple
        var zones: [String]?
    }

    /// What each exterior port's peer offers now, by port and first network number, whether or not
    /// the routing table uses it. See ``restoreExteriorRoutes()``.
    private var exteriorReports: [String: [UInt16: ExteriorReport]] = [:]
    /// What each exterior port's peer may still ask this router for.
    private var answerAllowances: [String: AnswerAllowance] = [:]
    /// The last range each port was refused, so that a repeated one is logged once.
    private var refusedRanges: [String: AppleTalkNetworkRange] = [:]

    private var isRunning = false
    private var startedAt: Date?

    private var totalForwarded: UInt64 = 0
    private var totalDropped: UInt64 = 0
    private var totalLocalDelivered: UInt64 = 0
    private var hopLimitDrops: UInt64 = 0
    private var noRouteDrops: UInt64 = 0
    private var checksumDrops: UInt64 = 0
    private var bogusSourceDrops: UInt64 = 0
    /// What the firewall blocked, also counted in `totalDropped`.
    private var firewallDrops: UInt64 = 0
    private let firewall = PacketFirewall()
    private let firewallLog: PacketFirewallLog
    /// Bounded per-router tracker of unicast `(source -> destination)` flows forwarded across
    /// distinct router ports (also mirrored into ``AppleTalkInterfaceTrafficRegistry/shared``
    /// for live Network Map cross-fabric `Node A -> Node B` packet pulses).
    private let routedFlowTracker = AppleTalkTrafficTracker()

    private var rtmpBroadcastTask: Task<Void, Never>?
    private var rtmpValidityTask: Task<Void, Never>?
    private var zipQueryTask: Task<Void, Never>?
    private var softSeedTasks: [String: Task<Void, Never>] = [:]
    private var nonSeedBootstrapTasks: [String: Task<Void, Never>] = [:]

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

        let portsToOpen: [any RouterPort]
        if let injectedPorts {
            portsToOpen = injectedPorts
        } else {
            portsToOpen = try makeDefaultPorts(from: config.ports)
        }

        isRunning = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        startedAt = Date()
        activePorts.removeAll()
        portOrder.removeAll()
        routingTable = RoutingTable()
        zit = ZoneInformationTable()
        pendingZIPQueries.removeAll()
        unannouncedNetworks.removeAll()
        refusedRanges.removeAll()

        do {
            for port in portsToOpen {
                guard isRunning, lifecycleGeneration == gen else { return }
                let packetQueue = makePacketQueue()
                var isRegistered = false
                defer {
                    if !isRegistered { packetQueue.stop() }
                }
                let addr = try await port.open(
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
                guard isRunning, lifecycleGeneration == gen else {
                    await port.close()
                    return
                }

                let alreadyLearnedExterior = port.config.kind.isExterior
                    && routingTable.entries.contains { $0.portID == port.id }
                var active = ActivePort(
                    port: port,
                    packetQueue: packetQueue,
                    address: addr,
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

                activePorts[port.id] = active
                isRegistered = true
                portOrder.append(port.id)

                // A peer whose port opened earlier already has its routing table and only learns of
                // later changes from an update (RFC 1504, Routing Information Update packets).
                if active.isSeeded, let range = active.networkRange {
                    await pushExteriorLocalSegmentUpdate(
                        for: range,
                        portID: port.id,
                        isExtended: port.isExtended,
                        eventCode: .netAdded
                    )
                }
            }
        } catch {
            if lifecycleGeneration == gen {
                await stop()
            }
            throw error
        }

        // Kick off non-seed and soft-seed discovery probes
        for portID in portOrder {
            guard isRunning, lifecycleGeneration == gen else { return }
            guard let active = activePorts[portID], !active.port.config.kind.isExterior else { continue }
            switch active.port.config.seedMode {
            case .seed:
                break
            case .nonSeed:
                await sendInitialDiscoveryProbes(on: portID)
                guard isRunning, lifecycleGeneration == gen, activePorts[portID] != nil else { continue }
                // tashrouter #6: Non-seed Ethernet ports keep retrying ZIP GetNetInfo (and
                // LocalTalk ports retry RTMP Request) until an existing seed router answers.
                let interval = config.nonSeedProbeInterval
                nonSeedBootstrapTasks[portID] = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: interval)
                        guard !Task.isCancelled, let self else { return }
                        let done = await self.retryNonSeedBootstrapIfNeeded(portID: portID)
                        if done { return }
                    }
                }
            case .softSeed:
                await sendInitialDiscoveryProbes(on: portID)
                guard isRunning, lifecycleGeneration == gen, activePorts[portID] != nil else { continue }
                let timeout = config.softSeedProbeTimeout
                softSeedTasks[portID] = Task { [weak self] in
                    let deadline = ContinuousClock.now + timeout
                    // Re-probe periodically across the soft-seed window (AIR 3.0.1 `actChkNet`
                    // retries GetNetInfo / Route Data Request before asserting fallback seed)
                    // so a single delayed reply under heavy CPU load never causes false fallback.
                    let retryInterval: Duration = timeout < .milliseconds(180)
                        ? timeout
                        : min(timeout / 3, .milliseconds(300))
                    while !Task.isCancelled {
                        let now = ContinuousClock.now
                        if now >= deadline { break }
                        let step = min(retryInterval, deadline - now)
                        try? await Task.sleep(for: step)
                        guard !Task.isCancelled, let self else { return }
                        if ContinuousClock.now < deadline {
                            await self.retrySoftSeedProbeIfNeeded(portID: portID)
                        }
                    }
                    guard !Task.isCancelled else { return }
                    await self?.completeSoftSeedFallbackIfNeeded(portID: portID)
                }
            }
        }

        guard isRunning, lifecycleGeneration == gen else { return }
        // Broadcast initial RTMP Data immediately on seeded ports so stations learn routes right away
        await broadcastRTMPDataAllPorts()
        guard isRunning, lifecycleGeneration == gen else { return }
        startPeriodicTimers()

        routerLogger.info("AppleTalkRouter started with \(portOrder.count) port(s)")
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
        let gen = lifecycleGeneration
        if onlyIfFree {
            let detachGen = portDetachGenerations[port.id] ?? 0
            await waitForProbes(overlapping: port)
            // A tunnel may lead to the same network, which is known only when its peer has answered.
            for active in Array(activePorts.values) { await active.port.waitForFirstRoutes() }
            guard isRunning, lifecycleGeneration == gen, (portDetachGenerations[port.id] ?? 0) == detachGen else {
                throw RouterConfigError.invalidPortSpec("Router stopped or port detached during attach")
            }
            try checkIsFree(port)
        }
        if activePorts[port.id] != nil {
            await detachPort(id: port.id)
        }
        guard isRunning, lifecycleGeneration == gen else {
            throw RouterConfigError.invalidPortSpec("Router stopped during port attach")
        }
        let portDetachGen = portDetachGenerations[port.id] ?? 0

        let packetQueue = makePacketQueue()
        var isRegistered = false
        defer {
            if !isRegistered { packetQueue.stop() }
        }
        let addr = try await port.open(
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

        guard isRunning,
              lifecycleGeneration == gen,
              (portDetachGenerations[port.id] ?? 0) == portDetachGen else {
            await port.close()
            throw RouterConfigError.invalidPortSpec("Router stopped or port detached during attach")
        }

        if onlyIfFree {
            // Checked again, because `open` suspends. Nothing suspends from here until the port has its route.
            do {
                try checkIsFree(port)
            } catch {
                await port.close()
                throw error
            }
        }

        // If another attachPort for the same ID completed while we were suspended, replace it cleanly.
        if activePorts[port.id] != nil {
            let beforeReplaceGen = portDetachGenerations[port.id] ?? 0
            await detachPort(id: port.id)
            guard isRunning,
                  lifecycleGeneration == gen,
                  (portDetachGenerations[port.id] ?? 0) == beforeReplaceGen &+ 1 else {
                await port.close()
                throw RouterConfigError.invalidPortSpec("Router stopped or port detached during attach")
            }
        }

        let alreadyLearnedExterior = port.config.kind.isExterior
            && routingTable.entries.contains { $0.portID == port.id }
        var active = ActivePort(
            port: port,
            packetQueue: packetQueue,
            address: addr,
            networkRange: nil,
            isSeeded: alreadyLearnedExterior,
            policy: port.config.forwardingPolicy
        )
        if !port.config.kind.isExterior && port.config.seedMode == .seed,
           let range = port.config.networkRange,
           connectCable(range, portID: port.id, isExtended: port.isExtended) {
            active.networkRange = range
            active.isSeeded = true
            zit.setCompleteZones(for: range, zones: port.config.seedZones, defaultZone: port.config.effectiveDefaultZone)
        }

        activePorts[port.id] = active
        isRegistered = true
        if !portOrder.contains(port.id) {
            portOrder.append(port.id)
        }
        if !port.config.kind.isExterior, active.isSeeded, let range = active.networkRange {
            await pushExteriorLocalSegmentUpdate(
                for: range,
                portID: port.id,
                isExtended: port.isExtended,
                eventCode: .netAdded
            )
        }
        await broadcastRTMPDataAllPorts()
        routerLogger.info("Hot-plugged router port '\(port.id)' (\(port.config.kind.rawValue))")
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

    // MARK: - Snapshots & Inspection

    public func snapshot() -> RouterSnapshot {
        let portSnapshots: [RouterPortSnapshot] = portOrder.compactMap { id in
            guard let active = activePorts[id] else { return nil }
            let zones: [String]
            let defaultZone: String?
            if let range = active.networkRange, let entry = zit.entry(for: range) {
                zones = entry.zones
                defaultZone = entry.effectiveDefaultZone
            } else {
                zones = active.port.config.zones
                defaultZone = active.port.config.effectiveDefaultZone
            }
            return RouterPortSnapshot(
                id: id,
                kind: active.port.config.kind,
                interface: active.port.config.interface,
                seedMode: active.port.config.seedMode,
                isExtended: active.port.isExtended,
                phase1TransitionEnabled: active.port.phase1TransitionEnabled,
                isActive: isRunning,
                isSeeded: active.isSeeded,
                joinedExistingRouter: active.joinedExistingRouter,
                address: active.address.node != 0 ? active.address : nil,
                networkRange: active.networkRange,
                zones: zones,
                defaultZone: defaultZone,
                rxPackets: active.rxPackets,
                txPackets: active.txPackets,
                forwardedPackets: active.forwardedPackets,
                droppedPackets: active.droppedPackets,
                localDeliveredPackets: active.localDeliveredPackets
            )
        }

        let routeSnapshots: [RouteTableEntrySnapshot] = routingTable.entries.map { entry in
            let zones = zit.localZones(for: entry.networkRange)
            return RouteTableEntrySnapshot(
                networkRange: entry.networkRange,
                portID: entry.portID,
                nextHop: entry.nextIR,
                hops: entry.distance,
                state: entry.state,
                isExtended: entry.isExtended,
                zones: zones
            )
        }

        var zoneToNets: [String: (display: String, nets: [AppleTalkNetworkRange], ports: Set<String>)] = [:]
        for route in routingTable.entries {
            for zone in zit.localZones(for: route.networkRange) {
                let key = zone.lowercased()
                var bucket = zoneToNets[key] ?? (zone, [], [])
                if !bucket.nets.contains(route.networkRange) {
                    bucket.nets.append(route.networkRange)
                }
                bucket.ports.insert(route.portID)
                zoneToNets[key] = bucket
            }
        }
        let zoneSnapshots: [ZoneTableEntrySnapshot] = zoneToNets.values
            .sorted { $0.display.lowercased() < $1.display.lowercased() }
            .map { bucket in
                ZoneTableEntrySnapshot(
                    zoneName: bucket.display,
                    networks: bucket.nets.sorted { $0.start < $1.start },
                    portIDs: bucket.ports.sorted()
                )
            }

        return RouterSnapshot(
            isRunning: isRunning,
            startedAt: startedAt,
            phase1TransitionRouting: config.phase1TransitionRouting,
            ports: portSnapshots,
            routes: routeSnapshots,
            zones: zoneSnapshots,
            stats: RouterStatsSnapshot(
                totalForwarded: totalForwarded,
                totalDropped: totalDropped,
                totalLocalDelivered: totalLocalDelivered,
                hopLimitDrops: hopLimitDrops,
                noRouteDrops: noRouteDrops,
                checksumDrops: checksumDrops,
                bogusSourceDrops: bogusSourceDrops,
                firewallDrops: firewallDrops
            )
        )
    }

    /// Manually trigger one RTMP validity aging tick (helpful for deterministic tests).
    public func runAgingTickNow() async {
        await performValidityAging()
    }

    /// Manually trigger one RTMP broadcast round across all seeded ports.
    public func broadcastRTMPNow() async {
        await broadcastRTMPDataAllPorts()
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

    private func performValidityAging() async {
        let exteriorPorts = Set(activePorts.values.filter { $0.port.config.kind.isExterior }.map(\.port.id))
        let preEntriesByRange = Dictionary(uniqueKeysWithValues: routingTable.entries.map { ($0.networkRange, $0) })
        let deletedRanges = routingTable.ageRoutes(excludingPorts: exteriorPorts)
        var deletedEntries: [RouteEntry] = []
        for range in deletedRanges {
            zit.removeNetwork(range)
            if let entry = preEntriesByRange[range] {
                deletedEntries.append(entry)
            }
        }
        if restoreExteriorRoutes() {
            // An outside peer's route took the place of one that was still in the table, but bad.
            for entry in routingTable.entries where exteriorPorts.contains(entry.portID) {
                guard let old = preEntriesByRange[entry.networkRange], !exteriorPorts.contains(old.portID),
                      !deletedRanges.contains(entry.networkRange) else { continue }
                deletedEntries.append(old)
            }
        }
        if !deletedEntries.isEmpty {
            // Validity aging only ever deletes indirect RTMP routes (distance > 0; Inside AppleTalk
            // 2nd Ed., Ch. 5 p. 5-23), so pushExteriorDeletion forwards ND updates to AURP peers
            // while never pushing indirect route events to directly-connected-only P2P ports.
            await pushExteriorDeletion(for: deletedEntries, sourcePortIsExterior: false)
        }
    }

    private func retrySoftSeedProbeIfNeeded(portID: String) async {
        guard isRunning, let active = activePorts[portID], !active.isSeeded,
              active.port.config.seedMode == .softSeed else {
            return
        }
        await sendInitialDiscoveryProbes(on: portID)
    }

    /// Periodically re-probe a `.nonSeed` port until it has learned its cable range AND
    /// (for extended Ethernet ports) its authoritative default zone via ZIP `GetNetInfo`
    /// (`lampmerchant/tashrouter #6`; *Inside AppleTalk, 2nd Ed.* Ch. 8 pp. 8-16, 8-20–8-21).
    /// Returns `true` when bootstrapping is complete and the retry task may exit.
    private func retryNonSeedBootstrapIfNeeded(portID: String) async -> Bool {
        guard isRunning, let active = activePorts[portID],
              active.port.config.seedMode == .nonSeed else {
            nonSeedBootstrapTasks.removeValue(forKey: portID)
            return true
        }
        if active.isSeeded && (!active.port.isExtended || active.learnedDefaultZoneFromGNI) {
            nonSeedBootstrapTasks.removeValue(forKey: portID)
            return true
        }
        if active.port.isExtended {
            // Extended non-seed Ethernet port: send ZIP GetNetInfo with empty (NIL) zone name
            // to acquire the authoritative cable range + default zone (Shiva FastPath / Netatalk / tashrouter #6).
            await sendZIPGetNetInfoBootstrap(on: portID)
            if !active.isSeeded {
                let rtmpReq = DDPDatagram(
                    source: AppleTalkAddress(network: active.address.network, node: active.address.node, socket: RTMPConstants.socket),
                    destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
                    protocolType: RTMPConstants.requestProtocolType,
                    payload: RTMPBuilder.routeDataRequestPacket(splitHorizon: true)
                )
                await transmit(rtmpReq, outPort: portID, target: .broadcast)
            }
        } else {
            // Non-extended LocalTalk port: ZIP GetNetInfo is never used on LocalTalk; retry RTMP Request.
            await sendInitialDiscoveryProbes(on: portID)
        }
        return false
    }

    /// Transmit a ZIP `GetNetInfo` Request with NIL (empty) zone name on an extended port and
    /// arm `pendingGetNetInfoRequest = true` so the matching `GetNetInfoReply` is accepted
    /// (`lampmerchant/tashrouter #6`, *Inside AppleTalk* Ch. 8 pp. 8-16–8-17).
    private func sendZIPGetNetInfoBootstrap(on portID: String) async {
        guard var active = activePorts[portID], active.port.isExtended else { return }
        active.pendingGetNetInfoRequest = true
        activePorts[portID] = active
        let gni = DDPDatagram(
            source: AppleTalkAddress(network: active.address.network, node: active.address.node, socket: ZIPConstants.socket),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: ZIPConstants.socket),
            protocolType: ZIPConstants.ddpProtocolType,
            payload: ZIPBuilder.getNetInfoRequest(zoneName: "")
        )
        await transmit(gni, outPort: portID, target: .broadcast)
    }

    /// Completes `.softSeed` fallback for `portID` after `softSeedProbeTimeout` elapses with no
    /// response from an existing seed router (*Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-16–5-18,
    /// Ch. 8 p. 8-16).
    ///
    /// Transitions the port from its provisional startup-range address (`0xFF00...0xFFFE`) into
    /// its configured fallback range, registers the directly connected route & zone list,
    /// broadcasts initial RTMP Data, and notifies eligible exterior ports (`P2PRouterPort` /
    /// `AURPRouterPort`) so already-connected P2P peers immediately learn the newly seeded local
    /// LAN segment.
    private func completeSoftSeedFallbackIfNeeded(portID: String) async {
        softSeedTasks.removeValue(forKey: portID)
        guard isRunning, var active = activePorts[portID], !active.isSeeded,
              active.port.config.seedMode == .softSeed,
              let range = active.port.config.networkRange else {
            return
        }
        guard connectCable(range, portID: portID, isExtended: active.port.isExtended) else { return }
        active.networkRange = range
        active.isSeeded = true
        active.joinedExistingRouter = false
        active.pendingGetNetInfoRequest = false
        activePorts[portID] = active
        zit.setCompleteZones(
            for: range,
            zones: active.port.config.seedZones,
            defaultZone: active.port.config.effectiveDefaultZone
        )
        // Re-acquire an AARP/node address inside the fallback cable range if the port opened
        // in the provisional AppleTalk startup range (0xFF00...0xFFFE).
        if !range.contains(active.address.network) {
            // The node the port holds was probed. LocalTalk ports take what they are given without
            // probing again, and `preferredNode` may belong to a Mac, so it only counts when none is held.
            let prefNode = active.address.node != 0 ? active.address.node : (active.port.config.preferredNode ?? 1)
            try? await active.port.updateAddress(network: range.start, node: prefNode)
            let newAddr = await active.port.currentAddress()
            if var refreshed = activePorts[portID] {
                refreshed.address = newAddr
                activePorts[portID] = refreshed
            }
        }
        guard isRunning, activePorts[portID] != nil else { return }
        routerLogger.info("Soft-seed port '\(portID)' heard no existing router; seeding \(range.start)-\(range.end) (\(active.port.config.zones.joined(separator: ", ")))")
        await broadcastRTMPData(outPort: portID)
        await pushExteriorLocalSegmentUpdate(
            for: range,
            portID: portID,
            isExtended: active.port.isExtended,
            eventCode: .netAdded
        )
    }

    /// Broadcast initial RTMP Route Data Request (`0x02`) and (on extended ports) ZIP `GetNetInfo`
    /// discovery probes when bringing up a non-seed or soft-seed port.
    ///
    /// Per *Inside AppleTalk, Second Edition*, Chapter 5 (pp. 5-16–5-17) and verified in
    /// `Apple Internet Router 3.0.1` (`Router` `CODE 2` `actChkNet` `0x1086..0x1112` & `SENDRDR`
    /// `0x3a46`), sending Route Data Request with split horizon (`0x02`) rather than bare RTMP
    /// Request (`0x01`) elicits the cable range AND remote routing table immediately instead of
    /// waiting up to 10 seconds for the next periodic RTMP broadcast.
    private func sendInitialDiscoveryProbes(on portID: String) async {
        guard let active = activePorts[portID] else { return }
        // AIR 3.0.1 CODE 2 actChkNet (0x10da) & SENDRDR (0x3a46): DDP type 5 payload [0x02]
        // (Route Data Request with split horizon) to (0, 0xFF, socket 1).
        let rtmpReq = DDPDatagram(
            source: AppleTalkAddress(network: active.address.network, node: active.address.node, socket: RTMPConstants.socket),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
            protocolType: RTMPConstants.requestProtocolType,
            payload: RTMPBuilder.routeDataRequestPacket(splitHorizon: true)
        )
        await transmit(rtmpReq, outPort: portID, target: .broadcast)

        // When Phase 1 transition routing is enabled on an extended EtherTalk port, also probe
        // over Ethernet II 0x809B so a soft-seed/non-seed port can discover an existing Phase 1 router.
        if active.port.isExtended && active.port.phase1TransitionEnabled {
            await transmit(rtmpReq, outPort: portID, target: .phase1Broadcast)
        }

        if active.port.isExtended {
            await sendZIPGetNetInfoBootstrap(on: portID)
        }
    }

    // MARK: - DDP Forwarder (Inside AppleTalk Ch. 4 & Ch. 5 Fig. 5-7)

    private func handleIncomingPacket(_ packet: IncomingRouterPacket) async {
        guard isRunning, var ingress = activePorts[packet.portID] else { return }
        ingress.rxPackets += 1
        activePorts[packet.portID] = ingress

        let ddp = packet.datagram
        // Wire Doctor guard (`lampmerchant/tashrouter #8`): discard bogus Linux 6.9+ `0.0`
        // (and any `node == 0` / `node == 0xFF`) source datagrams cleanly before routing or
        // local socket delivery (*Inside AppleTalk* Ch. 1 p. 1-5, Ch. 4 pp. 4-6–4-7).
        guard DDPWireDoctor.isValidSource(ddp) else {
            bogusSourceDrops += 1
            recordDrop(on: packet.portID)
            routerLogger.debug("Dropped bogus DDP source \(ddp.source.network).\(ddp.source.node) on port '\(packet.portID)'")
            return
        }
        if ingress.port.config.kind.isFirewalled, isBlocked(packet, ingress: ingress) { return }
        let dest = ddp.destination

        // 1. Non-extended port (or Phase 1 EtherTalk frame) + short DDP header -> deliver to local router socket
        //    (Inside AppleTalk Ch. 5 Fig. 5-7 p. 5-26: short DDP is strictly link-local and never routed).
        if (!ingress.port.isExtended || packet.isPhase1Frame) && ddp.isShortHeader {
            await deliverLocally(packet, effectivePortID: packet.portID)
            return
        }

        // 2. Addressed to this ingress port's router address or network-wide broadcast
        let netMatchesIngress = (dest.network == 0) || (ingress.address.network != 0 && dest.network == ingress.address.network)
        if netMatchesIngress && (dest.node == 0xFF || dest.node == ingress.address.node) {
            await deliverLocally(packet, effectivePortID: packet.portID)
            return
        }

        // 3. Network-specific broadcast inside ingress port's cable range -> discard (never re-broadcast)
        if let ingressRange = ingress.networkRange,
           ingressRange.contains(dest.network),
           dest.node == 0xFF {
            recordDrop(on: packet.portID)
            return
        }

        // Startup range (0xFF00..0xFFFE) is strictly link-local and never routed across ports
        if (0xFF00...0xFFFE).contains(dest.network) {
            recordDrop(on: packet.portID)
            return
        }

        // 4. Routing table lookup
        guard let route = routingTable.lookup(network: dest.network) else {
            noRouteDrops += 1
            recordDrop(on: packet.portID)
            return
        }

        // Another router on the cable, such as one that connects to GlobalTalk, passes on traffic from
        // networks that are as foreign as those behind a tunnel.
        if !ingress.port.config.kind.isFirewalled, !isFromCable(ddp, of: ingress),
           isBlocked(packet, ingress: ingress) { return }

        // 5. Directly connected destination (distance == 0)
        if route.distance == 0 {
            guard let egress = activePorts[route.portID] else {
                recordDrop(on: packet.portID)
                return
            }

            // Node 0x00 = "any router directly connected to target network" (e.g. NBP FwdReq;
            // Inside AppleTalk 2nd Ed., Ch. 4 p. 4-7, Ch. 5 Fig. 5-7 p. 5-26).
            if dest.node == 0x00 {
                if route.portID != packet.portID && !isCrossPortFlowAllowed(
                    ingress: ingress,
                    egress: egress,
                    destinationRoute: route,
                    sourceNetwork: ddp.source.network,
                    nbpRequestorNetwork: Self.nbpRequestorNetwork(in: ddp)
                ) {
                    recordDrop(on: packet.portID)
                    return
                }
                await deliverLocally(packet, effectivePortID: route.portID)
                return
            }

            // Addressed directly to router's own address on the egress port
            if dest.network == egress.address.network && dest.node == egress.address.node {
                await deliverLocally(packet, effectivePortID: route.portID)
                return
            }

            // Inside AppleTalk, 2nd Ed., Ch. 4 p. 4-17 ("Hop counts") & Ch. 5 Fig. 5-7 (p. 5-26):
            // An IR receiving a datagram with hopCount == 15 MUST NOT forward it to another IR,
            // BUT if the destination node is on a network directly connected to this IR (distance == 0),
            // the IR MUST deliver it to that destination node. Clamp hopCount at 15 (maxDistance) so
            // the 4-bit DDP hop-count field never wraps past 15 on direct delivery.
            let crossingPorts = (route.portID != packet.portID)

            // Enforce exterior isolation and P2P directly-connected-LAN-only bridging before
            // either local broadcast delivery or egress transmission.
            if crossingPorts && !isCrossPortFlowAllowed(
                ingress: ingress,
                egress: egress,
                destinationRoute: route,
                sourceNetwork: ddp.source.network,
                nbpRequestorNetwork: Self.nbpRequestorNetwork(in: ddp)
            ) {
                recordDrop(on: packet.portID)
                return
            }

            // Directed broadcast to egress port's own net -> deliver locally AND forward out egress
            if dest.network == egress.address.network && dest.node == 0xFF {
                await deliverLocally(packet, effectivePortID: route.portID)
            }

            if !crossingPorts {
                // The destination is on the cable the datagram came from, so its sender should not
                // have used a router. Help a station that did, but never repeat a link-level
                // broadcast (every router on the cable would), and count the hop like any other so
                // that no loop between routers can be endless (Ch. 4 p. 4-17).
                guard !packet.wasBroadcastOrMulticast, ddp.hopCount < RTMPConstants.maxDistance else {
                    recordDrop(on: packet.portID)
                    return
                }
            }

            let nextHopCount = min(ddp.hopCount + 1, RTMPConstants.maxDistance)
            let forwarded = DDPDatagram(
                source: ddp.source,
                destination: ddp.destination,
                protocolType: ddp.protocolType,
                payload: ddp.payload,
                hopCount: nextHopCount,
                checksum: ddp.checksum,
                isShortHeader: false
            )
            let target: RouterPortDeliveryTarget = (dest.node == 0xFF) ? .broadcast : .unicast(dest)
            await forwardPacket(
                forwarded,
                ingressPortID: packet.portID,
                egressPortID: route.portID,
                destinationRoute: route,
                target: target
            )
            // If forwarding a directed broadcast onto a Phase 1 transition EtherTalk port's
            // single cable network, also emit a Phase 1 Ethernet II 0x809B broadcast so Phase 1
            // stations on the same cable receive it.
            if dest.node == 0xFF,
               egress.port.isExtended && egress.port.phase1TransitionEnabled,
               dest.network == egress.address.network {
                await forwardPacket(
                    forwarded,
                    ingressPortID: packet.portID,
                    egressPortID: route.portID,
                    destinationRoute: route,
                    target: .phase1Broadcast
                )
            }
            return
        }

        // 6. Remote network (distance > 0) -> check hopCount < 15, increment, forward to nextIR or AURP/P2P tunnel
        guard ddp.hopCount < RTMPConstants.maxDistance else {
            hopLimitDrops += 1
            recordDrop(on: packet.portID)
            return
        }

        let forwarded = DDPDatagram(
            source: ddp.source,
            destination: ddp.destination,
            protocolType: ddp.protocolType,
            payload: ddp.payload,
            hopCount: ddp.hopCount + 1,
            checksum: ddp.checksum,
            isShortHeader: false
        )
        let target: RouterPortDeliveryTarget = route.nextIR.map { .unicast($0) } ?? .unicast(dest)
        await forwardPacket(
            forwarded,
            ingressPortID: packet.portID,
            egressPortID: route.portID,
            destinationRoute: route,
            target: target
        )
    }

    /// Checks a datagram from another network, and records it when it must not go on.
    private func isBlocked(_ packet: IncomingRouterPacket, ingress: ActivePort) -> Bool {
        let datagram = packet.datagram
        // A tunnel's sender, or the address that gets the answers to its name lookup, cannot be on a cable
        // here, nor behind another port: the answers would go to somebody else.
        let isForged = ingress.port.config.kind.isExterior && (
            isOnCableHere(datagram.source.network) || isElsewhere(datagram.source.network, than: ingress)
                || Self.nbpRequestorNetwork(in: datagram).map {
                    $0 == 0 || isOnCableHere($0) || isElsewhere($0, than: ingress)
                } == true
        )
        guard let rule = isForged ? .forgedSender : firewall.violation(in: datagram) else { return false }
        firewallDrops += 1
        recordDrop(on: packet.portID)
        firewallLog.record(rule, origin: packet.portID, datagram: datagram)
        return true
    }

    /// Whether `network` is somewhere else than behind the tunnel at `ingress`. A network without a route can be there:
    /// its peer may not have told its routes yet, or never does because this side only listens. P2P ports only let the
    /// numbers through that they gave to their peer's networks.
    private func isElsewhere(_ network: UInt16, than ingress: ActivePort) -> Bool {
        let portID = ingress.port.id
        guard ingress.port.config.kind == .aurp, let route = routingTable.lookup(network: network),
              route.portID != portID else { return false }
        // The table has only the best of several routes.
        return exteriorReports[portID]?.values.contains {
            $0.route.rangeStart <= network && network <= $0.route.rangeEnd
        } != true
    }

    /// Whether a station of the cable at `ingress` sent `datagram` itself. Each router on the way counts a hop
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-17).
    private func isFromCable(_ datagram: DDPDatagram, of ingress: ActivePort) -> Bool {
        let network = datagram.source.network
        return datagram.hopCount == 0
            && (Self.isNeverRouted(network) || ingress.networkRange?.contains(network) == true)
    }

    /// Whether `network` means "this cable" to every node: 0 (*Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-21), and
    /// the startup range (p. 4-8).
    private static func isNeverRouted(_ network: UInt16) -> Bool {
        network == 0 || (0xFF00...0xFFFE).contains(network)
    }

    private func isOnCableHere(_ network: UInt16) -> Bool {
        Self.isNeverRouted(network) || routingTable.lookup(network: network).map(isDirectlyConnectedLocalRoute) ?? false
    }

    /// Returns `true` iff `entry` represents a directly connected local segment on a non-exterior
    /// port (`distance == 0 && nextIR == nil` per *Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-8–5-9,
    /// Fig. 5-3, and p. 5-21).
    ///
    /// Indirect multi-hop routes (`distance >= 1` or `nextIR != nil`) learned via RTMP from an
    /// external router on the same LAN (such as Apple Internet Router 3.0 or `jrouter` on
    /// GlobalTalk) return `false` and must never be exported or bridged to `.p2p` exterior ports.
    private func isDirectlyConnectedLocalRoute(_ entry: RouteEntry) -> Bool {
        guard let port = activePorts[entry.portID] else { return false }
        return !port.port.config.kind.isExterior && entry.distance == 0 && entry.nextIR == nil
    }

    /// Returns `true` iff `sourceNetwork` belongs to a directly connected local segment on
    /// `ingress` (`distance == 0 && nextIR == nil` per *Inside AppleTalk, 2nd Ed.*, Ch. 5
    /// pp. 5-8–5-9, Fig. 5-3), or is `0` (an unnumbered/startup local node on the directly
    /// attached cable per *Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-6, 4-8, 4-21 "Network number
    /// equivalence").
    ///
    /// Returns `false` for packets arriving on a local LAN port from a remote network behind an
    /// external router (e.g., a remote GlobalTalk Mac routed through Apple Internet Router 3.0),
    /// ensuring remote networks can never enter `.p2p` tunnels through local LAN bridging.
    private func isSourceDirectlyConnected(sourceNetwork: UInt16, onIngress ingress: ActivePort) -> Bool {
        guard !ingress.port.config.kind.isExterior else { return false }
        // Inside AppleTalk 2nd Ed., Ch. 4 p. 4-6 & p. 4-21: network 0 denotes an unnumbered
        // local node on the directly attached segment ("zero matches anything").
        if sourceNetwork == 0 {
            return true
        }
        guard let route = routingTable.lookup(network: sourceNetwork) else {
            return false
        }
        return route.portID == ingress.port.id && route.distance == 0 && route.nextIR == nil
    }

    /// Extracts the NBP requestor's network number from single-tuple NBP request datagrams
    /// (`BrRq`, `LkUp`, `FwdReq`; *Inside AppleTalk, 2nd Ed.*, Ch. 7 pp. 7-14–7-16, Fig. 7-2)
    /// so cross-port isolation checks validate the true originator even when an external LAN
    /// router rewrote the outer DDP source address on an NBP `FwdReq` (Ch. 8 p. 8-19).
    private static func nbpRequestorNetwork(in datagram: DDPDatagram) -> UInt16? {
        guard datagram.protocolType == DDPConstants.protocolNBP,
              let parsed = NBPParser.parseSingleTupleRequest(datagram.payload) else {
            return nil
        }
        return parsed.tuple.network
    }

    /// Evaluates whether DDP traffic or NBP forwarding may cross between two distinct ports.
    ///
    /// Security & GlobalTalk topology invariants:
    /// 1. **Exterior-to-exterior transit is unconditionally forbidden** (`.p2p <-> .p2p`,
    ///    `.p2p <-> .aurp`, and `.aurp <-> .aurp`). AfterTalk bridges local non-exterior LAN
    ///    ports to each exterior peer (governed by `allowLocalLANBridge`), never exterior <->
    ///    exterior — eliminating confused-deputy privilege escalation and exterior routing loops.
    /// 2. **P2P Local LAN Bridging is strictly restricted to directly connected local segments**
    ///    (`distance == 0 && nextIR == nil` per *Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-8–5-9,
    ///    Fig. 5-3):
    ///    - **P2P → Local LAN:** allowed only when `ingress.policy.allowLocalLANBridge == true`
    ///      AND `destinationRoute` is directly connected (`distance == 0 && nextIR == nil`). Any
    ///      packet targeting an indirect route via an external `nextIR` router (such as Apple
    ///      Internet Router 3.0 or `jrouter` on GlobalTalk) is dropped.
    ///    - **Local LAN → P2P:** allowed only when `egress.policy.allowLocalLANBridge == true`
    ///      AND `sourceNetwork` (plus `nbpRequestorNetwork` when present on NBP `BrRq`/`FwdReq`/
    ///      `LkUp`) originates on a directly connected segment of `ingress` (`distance == 0 &&
    ///      nextIR == nil`, or unnumbered local `0` per *Inside AppleTalk, 2nd Ed.*, Ch. 4
    ///      pp. 4-6, 4-8, 4-21). Any packet from a remote network behind an external router is
    ///      dropped.
    /// 3. **AURP exterior ports (`.aurp`)** preserve RFC 1504 multi-hop forwarding across local
    ///    non-exterior ports while still unconditionally forbidding exterior-to-exterior transit.
    private func isCrossPortFlowAllowed(
        ingress: ActivePort,
        egress: ActivePort,
        destinationRoute: RouteEntry,
        sourceNetwork: UInt16,
        nbpRequestorNetwork: UInt16? = nil
    ) -> Bool {
        let inKind = ingress.port.config.kind
        let outKind = egress.port.config.kind
        let inExt = inKind.isExterior
        let outExt = outKind.isExterior

        if inExt && outExt {
            // Unconditionally forbid ALL exterior-to-exterior transit (.p2p <-> .p2p,
            // .p2p <-> .aurp, and .aurp <-> .aurp).
            return false
        } else if inExt && !outExt {
            guard ingress.policy.allowLocalLANBridge else {
                return false
            }
            // P2P -> Local LAN: strictly restrict to directly connected local segments
            // (Inside AppleTalk 2nd Ed., Ch. 5 pp. 5-8..5-9, Fig. 5-3: distance == 0, nextIR == nil).
            // Never forward P2P packets through an external nextIR router (e.g., GlobalTalk).
            if inKind == .p2p {
                return destinationRoute.distance == 0 && destinationRoute.nextIR == nil
            }
            return true
        } else if !inExt && outExt {
            guard egress.policy.allowLocalLANBridge else {
                return false
            }
            // Local LAN -> P2P: strictly restrict to packets originating on a directly connected
            // local segment of `ingress` (distance == 0 && nextIR == nil, or unnumbered net 0 per
            // Inside AppleTalk 2nd Ed., Ch. 4 pp. 4-6, 4-21). Validate NBP tuple requestor too so
            // an external LAN router cannot proxy a GlobalTalk FwdReq/BrRq using its local source.
            if outKind == .p2p {
                guard isSourceDirectlyConnected(sourceNetwork: sourceNetwork, onIngress: ingress) else {
                    return false
                }
                if let nbpNet = nbpRequestorNetwork,
                   !isSourceDirectlyConnected(sourceNetwork: nbpNet, onIngress: ingress) {
                    return false
                }
                return true
            }
            return true
        }
        return true
    }

    /// Forwards a routed DDP datagram from `ingressPortID` out `egressPortID` after enforcing
    /// exterior isolation and P2P directly-connected-LAN-only guards (`Inside AppleTalk, 2nd Ed.`,
    /// Ch. 5 Fig. 5-7 pp. 5-25–5-26).
    private func forwardPacket(
        _ datagram: DDPDatagram,
        ingressPortID: String,
        egressPortID: String,
        destinationRoute: RouteEntry,
        target: RouterPortDeliveryTarget
    ) async {
        guard let ingress = activePorts[ingressPortID],
              let egress = activePorts[egressPortID] else {
            recordDrop(on: ingressPortID)
            return
        }

        // Enforce unconditional exterior isolation and strict P2P directly-connected-LAN-only bridging
        if ingressPortID != egressPortID && !isCrossPortFlowAllowed(
            ingress: ingress,
            egress: egress,
            destinationRoute: destinationRoute,
            sourceNetwork: datagram.source.network,
            nbpRequestorNetwork: Self.nbpRequestorNetwork(in: datagram)
        ) {
            recordDrop(on: ingressPortID)
            return
        }

        do {
            if ingressPortID == egressPortID, destinationRoute.distance == 0, case .unicast(let station) = target {
                // Another program on this computer, such as AfterTalk's file server, has the same
                // hardware address as this port and got the datagram already.
                guard try await egress.port.repeatDDP(datagram, to: station) else { return }
            } else {
                try await egress.port.sendDDP(datagram, target: target)
            }
            // Mutate `activePorts[egressPortID]` in-place AFTER the `await` suspension point so
            // concurrent actor-reentrant updates (`rxPackets`, `droppedPackets`, `txPackets`,
            // `policy`) on the same port are never clobbered by a stale pre-`await` struct copy.
            activePorts[egressPortID]?.txPackets += 1
            activePorts[egressPortID]?.forwardedPackets += 1
            totalForwarded += 1

            // Record cross-fabric unicast `(source -> destination)` flows for direct
            // `Node A -> Node B` Network Map pulses without touching per-interface Hub RX/TX
            // counters (*Inside AppleTalk, 2nd Ed.* Ch. 4 pp. 4-6–4-8, Ch. 5 Fig. 5-7).
            if ingressPortID != egressPortID,
               datagram.source.node != 0 && datagram.source.node != 0xFF,
               datagram.destination.node != 0 && datagram.destination.node != 0xFF {
                routedFlowTracker.recordPeerFlow(
                    sourceNetwork: datagram.source.network,
                    sourceNode: datagram.source.node,
                    destinationNetwork: datagram.destination.network,
                    destinationNode: datagram.destination.node
                )
                AppleTalkInterfaceTrafficRegistry.shared.recordRoutedFlow(
                    sourceNetwork: datagram.source.network,
                    sourceNode: datagram.source.node,
                    destinationNetwork: datagram.destination.network,
                    destinationNode: datagram.destination.node
                )
            }
        } catch {
            recordDrop(on: ingressPortID)
        }
    }

    private func transmit(_ datagram: DDPDatagram, outPort portID: String, target: RouterPortDeliveryTarget) async {
        guard let port = activePorts[portID]?.port else { return }
        do {
            try await port.sendDDP(datagram, target: target)
            // Mutate in-place after `await` so concurrent counter/policy updates are preserved.
            activePorts[portID]?.txPackets += 1
        } catch {
            routerLogger.debug("TX failed on port '\(portID)': \(error.localizedDescription)")
        }
    }

    private func recordDrop(on portID: String) {
        totalDropped += 1
        if var active = activePorts[portID] {
            active.droppedPackets += 1
            activePorts[portID] = active
        }
    }

    // MARK: - Local Router Socket Dispatch (1 RTMP, 2 NBP, 4 AEP, 6 ZIP)

    private func deliverLocally(_ packet: IncomingRouterPacket, effectivePortID: String) async {
        let ddp = packet.datagram

        // Verify DDP checksum on locally delivered long packets (Inside AppleTalk Ch. 4 p. 4-17)
        if !DDPHelper.verifyChecksum(ddp) {
            checksumDrops += 1
            recordDrop(on: packet.portID)
            return
        }

        totalLocalDelivered += 1
        if var active = activePorts[packet.portID] {
            active.localDeliveredPackets += 1
            activePorts[packet.portID] = active
        }

        switch ddp.destination.socket {
        case DDPConstants.rtmpSocket:
            await handleRTMPSocket(packet, effectivePortID: effectivePortID)
        case DDPConstants.nisSocket:
            await handleNBPSocket(packet, effectivePortID: effectivePortID)
        case DDPConstants.aepSocket:
            await handleAEPSocket(packet, effectivePortID: effectivePortID)
        case DDPConstants.zisSocket:
            await handleZIPSocket(packet, effectivePortID: effectivePortID)
        default:
            break
        }
    }

    // MARK: - RTMP Engine (Socket 1, Inside AppleTalk Ch. 5)

    private func handleRTMPSocket(_ packet: IncomingRouterPacket, effectivePortID: String) async {
        let ddp = packet.datagram
        guard let ingress = activePorts[packet.portID] else { return }
        let addressedPort = activePorts[effectivePortID] ?? ingress

        // RTMP Request / Route Data Request (DDP Type 5)
        if ddp.protocolType == RTMPConstants.requestProtocolType, let fn = ddp.payload.first {
            guard addressedPort.isSeeded, let range = addressedPort.networkRange else { return }
            // An outside peer only learns about networks that are open to it.
            let visible = networksVisible(toPort: packet.portID)
            guard visible?.contains(range.start) != false, takeRequest(from: packet.portID) else { return }
            let routerSrc = AppleTalkAddress(network: addressedPort.address.network, node: addressedPort.address.node, socket: RTMPConstants.socket)
            let replyAsPhase1 = !ingress.port.isExtended || packet.isPhase1Frame

            switch fn {
            case RTMPConstants.requestFunction:
                let payload = replyAsPhase1
                    ? RTMPBuilder.nonExtendedResponsePacket(
                        routerNet: addressedPort.address.network,
                        routerNode: addressedPort.address.node
                    )
                    : RTMPBuilder.extendedResponsePacket(
                        routerNet: addressedPort.address.network,
                        routerNode: addressedPort.address.node,
                        rangeStart: range.start,
                        rangeEnd: range.end
                    )
                let reply = DDPDatagram(
                    source: routerSrc,
                    destination: ddp.source,
                    protocolType: RTMPConstants.dataProtocolType,
                    payload: payload
                )
                await sendReply(
                    reply,
                    to: ddp.source,
                    preferredPort: packet.portID,
                    sourceLink: packet.sourceLinkAddress,
                    preferPhase1Frame: packet.isPhase1Frame
                )

            case RTMPConstants.routeDataRequestSplitHorizon, RTMPConstants.routeDataRequestNoSplitHorizon:
                let splitHorizon = (fn == RTMPConstants.routeDataRequestSplitHorizon)
                let zitSnapshot = zit
                let tuples = routingTable.tuplesForBroadcast(
                    outPort: packet.portID,
                    splitHorizon: splitHorizon,
                    phase1NonExtended: packet.isPhase1Frame,
                    zoneCountForRange: { zitSnapshot.localZones(for: $0).count }
                ).filter { visible?.contains($0.networkRange.start) != false }
                let effectiveRange = replyAsPhase1
                    ? AppleTalkNetworkRange(start: addressedPort.address.network, end: addressedPort.address.network)
                    : range
                let payloads = RTMPBuilder.dataPackets(
                    routerNet: addressedPort.address.network,
                    routerNode: addressedPort.address.node,
                    portRange: effectiveRange,
                    isExtended: !replyAsPhase1,
                    tuples: tuples
                )
                for payload in payloads {
                    let reply = DDPDatagram(
                        source: routerSrc,
                        destination: ddp.source,
                        protocolType: RTMPConstants.dataProtocolType,
                        payload: payload
                    )
                    await sendReply(
                        reply,
                        to: ddp.source,
                        preferredPort: packet.portID,
                        sourceLink: packet.sourceLinkAddress,
                        preferPhase1Frame: packet.isPhase1Frame
                    )
                }

            default:
                break
            }
            return
        }

        // RTMP Data / Response (DDP Type 1)
        if ddp.protocolType == RTMPConstants.dataProtocolType,
           let rtmp = RTMPParser.parseDataPacket(ddp.payload) {
            // Exterior ports (.aurp and .p2p) sync routes exclusively via their control channel
            // (AURP RI-Rsp/RI-Upd or P2P "ctrl" + NetworkNumberRemapper; docs/P2P_PROTOCOL.md §5.2).
            // Never accept raw RTMP Data broadcasts to seed or inject un-remapped routes on exterior ports.
            guard !ingress.port.config.kind.isExterior else { return }

            // Ignore packets from ourselves
            if rtmp.header.routerAddress.network == ingress.address.network &&
               rtmp.header.routerAddress.node == ingress.address.node {
                return
            }

            // Cap the rate of the (table-sized, with AURP) route merge on an already-seeded port so
            // a node spamming RTMP Data on the cable cannot drive unbounded work. First-time cable-
            // range acquisition below is never throttled — a port must always be able to learn its
            // range from the seed router on the wire.
            if ingress.isSeeded {
                guard takeRTMPDataMerge(on: packet.portID) else {
                    recordDrop(on: packet.portID)
                    return
                }
            }

            // Non-seed or soft-seed range acquisition from existing seed router
            let learnedRange = rtmp.header.networkRange
            var joined: ActivePort?
            if !ingress.isSeeded {
                guard Self.isAssignableRange(learnedRange) else { return }
                // Another router is on this cable, so this port must not seed a range of its own.
                softSeedTasks.removeValue(forKey: packet.portID)?.cancel()
                guard connectCable(learnedRange, portID: packet.portID, isExtended: ingress.port.isExtended) else {
                    return
                }
                // Commit `isSeeded = true` and `networkRange` synchronously BEFORE awaiting
                // `port.updateAddress(...)` so neither a concurrent `GetNetInfoReply` nor a
                // racing `completeSoftSeedFallbackIfNeeded` task can re-enter and seed the
                // fallback conflict range during the AARP suspension point.
                var updated = ingress
                updated.networkRange = learnedRange
                updated.isSeeded = true
                updated.joinedExistingRouter = true
                activePorts[packet.portID] = updated
                joined = updated
            }

            // The routes go in before anything suspends, so that a port that is being attached
            // (`checkIsFree`) never sees the new cable without the networks behind it.
            let hasTunnels = activePorts.values.contains { $0.port.config.kind == .aurp }
            let before = hasTunnels ? routingTable.entries : []
            let delta = routingTable.processRTMPData(
                tuples: rtmp.tuples,
                fromPort: packet.portID,
                sender: rtmp.header.routerAddress
            )
            for removed in delta.removed {
                zit.removeNetwork(removed)
            }
            for added in delta.added {
                zit.ensureNetwork(added)
            }
            restoreExteriorRoutes()

            if var updated = joined {
                if !learnedRange.contains(updated.address.network) {
                    let newNet = learnedRange.start
                    // The node the port holds was probed. LocalTalk ports take what they are given without
                    // probing again, and `preferredNode` may belong to a Mac, so it only counts when none is held.
                    let prefNode = updated.address.node != 0 ? updated.address.node : (updated.port.config.preferredNode ?? 2)
                    try? await updated.port.updateAddress(network: newNet, node: prefNode)
                    let newAddr = await updated.port.currentAddress()
                    if var refreshed = activePorts[packet.portID] {
                        refreshed.address = newAddr
                        activePorts[packet.portID] = refreshed
                        updated = refreshed
                    }
                    // Any RTMP Data arriving while `updateAddress` was awaiting AARP may have
                    // issued ZIP Queries using the old provisional startup address (0xFF00..0xFFFE),
                    // whose replies are dropped once the port moves into the learned cable range.
                    // Re-issue pending ZIP Queries immediately from the new routed address.
                    await sendPendingZIPQueries()
                }
                routerLogger.info("Port '\(packet.portID)' learned cable range \(learnedRange.start)-\(learnedRange.end) from router \(rtmp.header.routerNet).\(rtmp.header.routerNode)")
                await pushExteriorLocalSegmentUpdate(
                    for: learnedRange,
                    portID: packet.portID,
                    isExtended: updated.port.isExtended,
                    eventCode: .netAdded
                )
                await sendZIPQuery(for: [learnedRange.start], outPort: packet.portID, target: .broadcast)
                if updated.port.isExtended {
                    await sendZIPGetNetInfoBootstrap(on: packet.portID)
                }
            }

            if !delta.added.isEmpty {
                let targetAddr = AppleTalkAddress(network: rtmp.header.routerNet, node: rtmp.header.routerNode, socket: ZIPConstants.socket)
                await sendZIPQuery(for: delta.added.map(\.start), outPort: packet.portID, target: .unicast(targetAddr))
            }
            if hasTunnels {
                await pushIndirectRouteChanges(since: before)
            }
        }
    }

    private func broadcastRTMPDataAllPorts() async {
        for portID in portOrder {
            await broadcastRTMPData(outPort: portID)
        }
    }

    private func broadcastRTMPData(outPort portID: String) async {
        guard let active = activePorts[portID],
              !active.port.config.kind.isExterior,
              active.isSeeded,
              let range = active.networkRange else {
            return
        }

        let src = AppleTalkAddress(network: active.address.network, node: active.address.node, socket: RTMPConstants.socket)
        let dst = AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket)

        // The header depends on the cable the packet is for, each tuple on the network it describes
        // (*Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-15–5-17). So routers on LocalTalk learn about
        // ranges and networks with several zones as well. Other nodes there use the header only.
        let zitSnapshot = zit
        let tuples = routingTable.tuplesForBroadcast(
            outPort: portID,
            splitHorizon: true,
            phase1NonExtended: false
        )
        let payloads = RTMPBuilder.dataPackets(
            routerNet: active.address.network,
            routerNode: active.address.node,
            portRange: range,
            isExtended: active.port.isExtended,
            tuples: tuples
        )

        for payload in payloads {
            let pkt = DDPDatagram(
                source: src,
                destination: dst,
                protocolType: RTMPConstants.dataProtocolType,
                payload: payload
            )
            await transmit(pkt, outPort: portID, target: .broadcast)
        }

        // EtherTalk Phase 1 transition leg: when enabled on an extended Ethernet port, also
        // broadcast Phase 1 non-extended RTMP Data via Ethernet II 0x809B to FF:FF:FF:FF:FF:FF
        // so Phase 1 EtherTalk hosts and bridges learn THIS-NET, A-ROUTER, and Phase 1-safe routes.
        if active.port.isExtended && active.port.phase1TransitionEnabled {
            let phase1Tuples = routingTable.tuplesForBroadcast(
                outPort: portID,
                splitHorizon: true,
                phase1NonExtended: true,
                zoneCountForRange: { zitSnapshot.localZones(for: $0).count }
            )
            let phase1Range = AppleTalkNetworkRange(start: active.address.network, end: active.address.network)
            let phase1Payloads = RTMPBuilder.dataPackets(
                routerNet: active.address.network,
                routerNode: active.address.node,
                portRange: phase1Range,
                isExtended: false,
                tuples: phase1Tuples
            )
            for payload in phase1Payloads {
                let pkt = DDPDatagram(
                    source: src,
                    destination: dst,
                    protocolType: RTMPConstants.dataProtocolType,
                    payload: payload
                )
                await transmit(pkt, outPort: portID, target: .phase1Broadcast)
            }
        }
    }

    // MARK: - ZIP Engine (Socket 6, Inside AppleTalk Ch. 8)

    private func handleZIPSocket(_ packet: IncomingRouterPacket, effectivePortID: String) async {
        let ddp = packet.datagram
        guard let ingress = activePorts[packet.portID] else { return }
        let addressedPort = activePorts[effectivePortID] ?? ingress

        guard takeRequest(from: packet.portID) else {
            recordDrop(on: packet.portID)
            return
        }
        let usePhase1Semantics = !ingress.port.isExtended || packet.isPhase1Frame
        // The zones to answer from: an outside peer only learns about networks that are open to it.
        let visibleZones = networksVisible(toPort: packet.portID).map { zit.restricted(to: $0) } ?? zit

        // ATP-based ZIP queries: GetMyZone (7), GetZoneList (8), GetLocalZones (9)
        // Inside AppleTalk Ch. 8 p. 8-7: ATP ZIP requests may be addressed to any router port's ZIS;
        // replies MUST stamp `addressedPort.address` so the client's ATP TCB matches `(sourceAddr, TID)`,
        // and `GetLocalZones`/`GetMyZone` resolve the requestor's network range (not just ingress).
        if ddp.protocolType == DDPConstants.protocolATP {
            let requestorRange: AppleTalkNetworkRange?
            if ddp.source.network != 0, let srcRoute = routingTable.lookup(network: ddp.source.network) {
                requestorRange = srcRoute.networkRange
            } else {
                requestorRange = ingress.networkRange
            }
            guard let req = ZIPParser.parseATPQueryRequest(ddp.payload),
                  let replyPayload = visibleZones.buildATPZoneReply(
                    function: req.function,
                    transactionID: req.transactionID,
                    startIndex: req.startIndex,
                    portRange: requestorRange,
                    isExtendedPort: !usePhase1Semantics
                  ) else {
                return
            }
            let reply = DDPDatagram(
                source: AppleTalkAddress(network: addressedPort.address.network, node: addressedPort.address.node, socket: ZIPConstants.socket),
                destination: ddp.source,
                protocolType: DDPConstants.protocolATP,
                payload: replyPayload
            )
            await sendReply(
                reply,
                to: ddp.source,
                preferredPort: packet.portID,
                sourceLink: packet.sourceLinkAddress,
                preferPhase1Frame: packet.isPhase1Frame
            )
            return
        }

        guard ddp.protocolType == ZIPConstants.ddpProtocolType,
              let fn = ddp.payload.first else {
            return
        }

        switch fn {
        case ZIPConstants.getNetInfoRequest:
            guard let requestedZone = ZIPParser.parseGetNetInfoRequest(ddp.payload),
                  ingress.isSeeded,
                  let range = ingress.networkRange,
                  let replyPayload = zit.buildGetNetInfoReply(
                    for: range,
                    requestedZone: requestedZone,
                    supportsMulticast: ingress.port.supportsMulticast
                  ) else {
                return
            }

            // Inside AppleTalk Ch. 8 p. 8-9, 8-16:
            // If requestor's source network is neither in port range nor in startup range (0xFF00..0xFFFE)
            // and request was broadcast, reply must be broadcast; otherwise unicast (or direct MAC for startup range).
            let srcNet = ddp.source.network
            let inRange = range.contains(srcNet)
            let inStartup = (0xFF00...0xFFFE).contains(srcNet)
            let mustBroadcast = (!inRange && !inStartup && packet.wasBroadcastOrMulticast)

            let destAddr = mustBroadcast
                ? AppleTalkAddress(network: 0, node: 0xFF, socket: ddp.source.socket)
                : ddp.source
            let target: RouterPortDeliveryTarget = mustBroadcast
                ? .broadcast
                : (packet.sourceLinkAddress.map { .directLink($0) } ?? .unicast(ddp.source))

            let reply = DDPDatagram(
                source: AppleTalkAddress(network: ingress.address.network, node: ingress.address.node, socket: ZIPConstants.socket),
                destination: destAddr,
                protocolType: ZIPConstants.ddpProtocolType,
                payload: replyPayload
            )
            await transmit(reply, outPort: packet.portID, target: target)

        case ZIPConstants.getNetInfoReply:
            guard let reply = ZIPParser.parseGetNetInfoReply(ddp.payload) else { return }
            // tashrouter #6 & Inside AppleTalk Ch. 8 p. 8-16:
            // - Never mutate an authoritative `.seed` port from a `GetNetInfoReply` on the wire.
            // - Only consume `GetNetInfoReply` when THIS port actually issued a `GetNetInfo`
            //   bootstrap request (with empty NIL zone name); ignore unsolicited replies meant
            //   for other booting Macs on the same cable.
            guard ingress.port.config.seedMode != .seed,
                  ingress.port.isExtended,
                  ingress.pendingGetNetInfoRequest,
                  reply.requestedZoneName.isEmpty else {
                return
            }

            guard Self.isAssignableRange(reply.networkRange) else { return }
            softSeedTasks.removeValue(forKey: packet.portID)?.cancel()
            nonSeedBootstrapTasks.removeValue(forKey: packet.portID)?.cancel()

            if !ingress.isSeeded && !ingress.port.config.kind.isExterior {
                guard connectCable(
                    reply.networkRange, portID: packet.portID, isExtended: ingress.port.isExtended
                ) else { return }
                // Commit `isSeeded = true`, `networkRange`, and clear `pendingGetNetInfoRequest`
                // synchronously BEFORE awaiting `port.updateAddress(...)` to avoid actor-reentrancy
                // races with RTMP Data or the soft-seed fallback timer.
                var updated = ingress
                updated.networkRange = reply.networkRange
                updated.isSeeded = true
                updated.joinedExistingRouter = true
                updated.pendingGetNetInfoRequest = false
                updated.learnedDefaultZoneFromGNI = (reply.effectiveZone != nil)
                activePorts[packet.portID] = updated
                // Populate learned authoritative default zone immediately before any `await`.
                if let defZone = reply.effectiveZone {
                    zit.setDefaultZone(defZone, for: reply.networkRange)
                    if reply.onlyOneZone {
                        zit.setCompleteZones(for: reply.networkRange, zones: [defZone], defaultZone: defZone)
                    }
                }
                if !reply.networkRange.contains(updated.address.network) {
                    // The node the port holds was probed. LocalTalk ports take what they are given without
                    // probing again, and `preferredNode` may belong to a Mac, so it only counts when none is held.
                    let prefNode = updated.address.node != 0 ? updated.address.node : (updated.port.config.preferredNode ?? 2)
                    try? await updated.port.updateAddress(network: reply.networkRange.start, node: prefNode)
                    let newAddr = await updated.port.currentAddress()
                    if var refreshed = activePorts[packet.portID] {
                        refreshed.address = newAddr
                        activePorts[packet.portID] = refreshed
                    }
                    // Re-query any incomplete ZIT entries (for example, indirect routes learned via
                    // concurrent RTMP Data while `updateAddress` was still in the startup range)
                    // using our newly acquired cable-range address instead of waiting 10s for the
                    // next periodic ZIP Query timer (*Inside AppleTalk, 2nd Ed.*, Ch. 8 p. 8-13).
                    await sendPendingZIPQueries()
                }
                // Notify attached exterior ports (e.g. P2PRouterPort) now that this directly
                // connected local segment joined an existing seed router.
                await pushExteriorLocalSegmentUpdate(
                    for: reply.networkRange,
                    portID: packet.portID,
                    isExtended: updated.port.isExtended,
                    eventCode: .netAdded
                )
                // Per Shiva FastPath / tashrouter #6, send a ZIP Query after GNI reply to finish
                // building the full ZIT for this cable range (especially when multiple zones exist).
                if reply.effectiveZone == nil || !reply.onlyOneZone {
                    await sendZIPQuery(for: [reply.networkRange.start], outPort: packet.portID, target: .broadcast)
                }
                return
            }

            // Port was already seeded via RTMP Data before GNI Reply arrived: latch the
            // authoritative default zone from GNI Reply (`tashrouter #6`) and disarm pending state.
            var updated = ingress
            updated.joinedExistingRouter = true
            updated.pendingGetNetInfoRequest = false
            updated.learnedDefaultZoneFromGNI = (reply.effectiveZone != nil)
            activePorts[packet.portID] = updated
            if let defZone = reply.effectiveZone {
                zit.setDefaultZone(defZone, for: reply.networkRange)
                if reply.onlyOneZone {
                    zit.setCompleteZones(for: reply.networkRange, zones: [defZone], defaultZone: defZone)
                } else {
                    await sendZIPQuery(for: [reply.networkRange.start], outPort: packet.portID, target: .broadcast)
                }
                await pushExteriorLocalSegmentUpdate(
                    for: reply.networkRange,
                    portID: packet.portID,
                    isExtended: updated.port.isExtended,
                    eventCode: .netZoneChange
                )
            }

        case ZIPConstants.query:
            guard let queriedNets = ZIPParser.parseQuery(ddp.payload) else { return }
            // Only routers send ZIP Queries. One on LocalTalk gets all zones of a network as well
            // (*Inside AppleTalk, 2nd Ed.*, Ch. 8 pp. 8-11–8-12); only Phase 1 knows just one.
            let pairs = visibleZones.answerZIPQuery(
                for: queriedNets, singleZoneOnly: packet.isPhase1Frame, maxBytes: bytesLeft(forAnswersTo: packet.portID)
            )
            guard !pairs.isEmpty else { return }
            let packets = ZIPBuilder.replyPackets(
                networkZones: pairs,
                allowExtendedReply: !packet.isPhase1Frame
            )
            for payload in packets {
                let reply = DDPDatagram(
                    source: AppleTalkAddress(network: addressedPort.address.network, node: addressedPort.address.node, socket: ZIPConstants.socket),
                    destination: ddp.source,
                    protocolType: ZIPConstants.ddpProtocolType,
                    payload: payload
                )
                await sendReply(
                    reply,
                    to: ddp.source,
                    preferredPort: packet.portID,
                    sourceLink: packet.sourceLinkAddress,
                    preferPhase1Frame: packet.isPhase1Frame
                )
            }

        case ZIPConstants.reply, ZIPConstants.extendedReply:
            guard let received = ZIPParser.parseReply(ddp.payload) else { return }
            // Anyone on any port can send a ZIP Reply. Only accept zones this router asked for
            // (*Inside AppleTalk, 2nd Ed.*, Ch. 8 p. 8-13), from the port and router it asked. The
            // zones of ranges it seeds itself are never asked for.
            let parsed = (
                isExtended: received.isExtended,
                countField: received.countField,
                entries: received.entries.filter { isExpectedZIPReply(for: $0.network, in: packet) }
            )
            guard !parsed.entries.isEmpty else { return }
            let affectedNets = Set(parsed.entries.map(\.network))
            let prevZonesByDirectPort: [String: (range: AppleTalkNetworkRange, isExtended: Bool, zones: [String])] = {
                var map: [String: (AppleTalkNetworkRange, Bool, [String])] = [:]
                for (pid, ap) in activePorts where !ap.port.config.kind.isExterior {
                    if let range = ap.networkRange, affectedNets.contains(range.start) {
                        map[pid] = (range, ap.port.isExtended, zit.localZones(for: range))
                    }
                }
                return map
            }()
            zit.ingestZIPReply(
                isExtended: parsed.isExtended,
                countField: parsed.countField,
                entries: parsed.entries
            )
            var announceable: [UInt16] = []
            for network in affectedNets where zit.entry(forNetworkStart: network)?.isComplete == true {
                pendingZIPQueries.removeValue(forKey: network)
                if unannouncedNetworks.remove(network) != nil { announceable.append(network) }
            }
            await pushIndirectRoutes(announceable, eventCode: .netAdded)
            // If this ZIP Reply updated the zone list for a directly connected local port
            // (distance == 0 && nextIR == nil), notify eligible exterior ports. Indirect routes
            // (e.g., GlobalTalk nets learned from an external AIR router) are NEVER included here.
            for (pid, prev) in prevZonesByDirectPort {
                let updatedZones = zit.localZones(for: prev.range)
                if updatedZones != prev.zones && !updatedZones.isEmpty {
                    await pushExteriorLocalSegmentUpdate(
                        for: prev.range,
                        portID: pid,
                        isExtended: prev.isExtended,
                        eventCode: .netZoneChange
                    )
                }
            }

        default:
            break
        }
    }

    /// Whether `packet` may answer our query for `network`'s zones.
    private func isExpectedZIPReply(for network: UInt16, in packet: IncomingRouterPacket) -> Bool {
        guard let query = pendingZIPQueries[network], query.portID == packet.portID else { return false }
        guard let router = query.router else { return true }
        let source = packet.datagram.source
        return source.network == router.network && source.node == router.node
    }

    private func sendPendingZIPQueries() async {
        let incomplete = zit.incompleteNetworks()
        guard !incomplete.isEmpty else { return }

        // Group incomplete networks by (portID, nextIR)
        var byTarget: [String: (portID: String, nextIR: AppleTalkAddress?, nets: [UInt16])] = [:]
        for net in incomplete {
            guard let route = routingTable.lookup(network: net) else { continue }
            guard let active = activePorts[route.portID], !active.port.config.kind.isExterior else { continue }
            let key = "\(route.portID):\(route.nextIR?.network ?? 0).\(route.nextIR?.node ?? 0)"
            var group = byTarget[key] ?? (route.portID, route.nextIR, [])
            group.nets.append(net)
            byTarget[key] = group
        }

        for group in byTarget.values {
            if let nextIR = group.nextIR {
                let dst = AppleTalkAddress(network: nextIR.network, node: nextIR.node, socket: ZIPConstants.socket)
                await sendZIPQuery(for: group.nets, outPort: group.portID, target: .unicast(dst))
            } else {
                await sendZIPQuery(for: group.nets, outPort: group.portID, target: .broadcast)
            }
        }
    }

    private func sendZIPQuery(
        for networks: [UInt16],
        outPort portID: String,
        target: RouterPortDeliveryTarget
    ) async {
        guard !networks.isEmpty, let active = activePorts[portID] else { return }
        let destAddr: AppleTalkAddress
        let router: AppleTalkAddress?
        switch target {
        case .unicast(let addr):
            destAddr = AppleTalkAddress(network: addr.network, node: addr.node, socket: ZIPConstants.socket)
            router = destAddr
        default:
            destAddr = AppleTalkAddress(network: 0, node: 0xFF, socket: ZIPConstants.socket)
            router = nil
        }
        for network in networks {
            pendingZIPQueries[network] = (portID, router)
        }
        // One Query counts its networks in a byte (Inside AppleTalk, 2nd Ed., Ch. 8, Fig. 8-1).
        for start in stride(from: 0, to: networks.count, by: 255) {
            let query = DDPDatagram(
                source: AppleTalkAddress(network: active.address.network, node: active.address.node, socket: ZIPConstants.socket),
                destination: destAddr,
                protocolType: ZIPConstants.ddpProtocolType,
                payload: ZIPBuilder.queryPacket(networks: Array(networks[start..<min(start + 255, networks.count)]))
            )
            await transmit(query, outPort: portID, target: target)
        }
    }

    // MARK: - NBP Router (Socket 2, Inside AppleTalk Ch. 7 & Ch. 8)

    private func handleNBPSocket(_ packet: IncomingRouterPacket, effectivePortID: String) async {
        let ddp = packet.datagram
        guard ddp.protocolType == DDPConstants.protocolNBP,
              let parsed = NBPParser.parseSingleTupleRequest(ddp.payload) else {
            return
        }

        switch parsed.function {
        case NBPConstants.brRq:
            await handleNBPBroadcastRequest(
                id: parsed.id,
                tuple: parsed.tuple,
                rawPayload: ddp.payload,
                sourceNetwork: ddp.source.network,
                ingressPortID: packet.portID,
                fromPhase1Frame: packet.isPhase1Frame
            )
        case NBPConstants.fwdReq:
            await handleNBPForwardRequest(
                id: parsed.id,
                tuple: parsed.tuple,
                rawPayload: ddp.payload,
                sourceNetwork: ddp.source.network,
                destinationNetwork: ddp.destination.network,
                ingressPortID: packet.portID,
                egressPortID: effectivePortID
            )
        default:
            break
        }
    }

    /// Processes an NBP Broadcast Request (`BrRq`, function 1) per *Inside AppleTalk, 2nd Ed.*,
    /// Ch. 7 (pp. 7-10–7-11) and Ch. 8 ("NBP routing in IRs", pp. 8-18–8-20).
    ///
    /// Converts `BrRq` to `LkUp` on directly connected target networks (`distance == 0`) and to
    /// `FwdReq` on remote networks (`distance >= 1`), while enforcing exterior isolation and strict
    /// P2P directly-connected-LAN-only bridging:
    /// - A `.p2p` peer's `BrRq` never triggers `FwdReq` toward an indirect `nextIR != nil` router
    ///   (e.g., Apple Internet Router / GlobalTalk) and only reaches directly connected local zones.
    /// - A remote host behind an external router (whose `sourceNetwork` or NBP `tuple.network` is
    ///   not directly connected on `ingressPortID`) never forwards `BrRq` into `.p2p` ports.
    private func handleNBPBroadcastRequest(
        id nbpID: UInt8,
        tuple: NBPTuple,
        rawPayload: Data,
        sourceNetwork: UInt16,
        ingressPortID: String,
        fromPhase1Frame: Bool
    ) async {
        guard let ingress = activePorts[ingressPortID] else { return }
        guard takeRequest(from: ingressPortID) else {
            recordDrop(on: ingressPortID)
            return
        }

        // Resolve target zone: "*" or "" maps to ingress port's zone (Inside AppleTalk Ch. 8 p. 8-19)
        var targetZone = tuple.zone
        var zoneWasSubstituted = false
        if targetZone.isEmpty || targetZone == "*" {
            if let range = ingress.networkRange,
               let entry = zit.entry(for: range),
               entry.isComplete,
               let defaultZone = entry.effectiveDefaultZone {
                targetZone = defaultZone
                zoneWasSubstituted = true
            } else {
                // Zone unknown for non-extended port -> broadcast LkUp locally on ingress port only
                guard let lkUpPayload = NBPBuilder.rewriteFunction(rawPayload, to: NBPConstants.lookup) else { return }
                let dest = AppleTalkAddress(
                    network: (ingress.port.isExtended && !fromPhase1Frame) ? 0 : ingress.address.network,
                    node: 0xFF,
                    socket: NBPConstants.nisSocket
                )
                let pkt = DDPDatagram(
                    source: AppleTalkAddress(network: ingress.address.network, node: ingress.address.node, socket: NBPConstants.nisSocket),
                    destination: dest,
                    protocolType: DDPConstants.protocolNBP,
                    payload: lkUpPayload,
                    hopCount: 1
                )
                await transmit(pkt, outPort: ingressPortID, target: fromPhase1Frame ? .phase1Broadcast : .broadcast)
                return
            }
        }

        let requestorAddr = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
        let matchingNetworks = zit.networks(inZone: targetZone)
        var forwardedByPort: [String: Int] = [:]

        for range in matchingNetworks {
            guard let route = routingTable.lookup(network: range.start),
                  let egress = activePorts[route.portID] else {
                continue
            }
            // Enforce exterior isolation and P2P directly-connected-LAN-only bridging:
            // - P2P -> Local LAN: rejects indirect routes (distance > 0 || nextIR != nil) so
            //   GlobalTalk zones behind an external LAN router never receive FwdReq.
            // - Local LAN -> P2P: rejects remote sources (checking both DDP source and NBP tuple
            //   requestor network) so external GlobalTalk hosts never probe P2P peers.
            if route.portID != ingressPortID && !isCrossPortFlowAllowed(
                ingress: ingress,
                egress: egress,
                destinationRoute: route,
                sourceNetwork: sourceNetwork,
                nbpRequestorNetwork: tuple.network
            ) {
                continue
            }

            // A peer can put thousands of its networks in one zone. Each would get a packet for every lookup.
            if route.distance > 0 {
                guard forwardedByPort[route.portID, default: 0] < Self.maxForwardedLookups else { continue }
                forwardedByPort[route.portID, default: 0] += 1
            }
            guard takeBytes(rawPayload.count, forAnswersTo: ingressPortID) else { break }

            if route.distance == 0 {
                // Directly connected target network -> convert BrRq directly to LkUp on egress port
                let lkUpPayload: Data
                if zoneWasSubstituted {
                    lkUpPayload = NBPBuilder.lookupPacket(
                        object: tuple.object,
                        type: tuple.type,
                        zone: targetZone,
                        id: nbpID,
                        address: requestorAddr
                    )
                } else {
                    lkUpPayload = NBPBuilder.rewriteFunction(rawPayload, to: NBPConstants.lookup) ?? rawPayload
                }
                await sendNBPLookup(payload: lkUpPayload, zone: targetZone, outPort: route.portID)
            } else {
                // Remote network -> send NBP FwdReq (function 4) to (range.start, node 0x00, socket 2)
                let fwdPayload: Data
                if zoneWasSubstituted {
                    fwdPayload = NBPBuilder.forwardRequestPacket(
                        object: tuple.object,
                        type: tuple.type,
                        zone: targetZone,
                        id: nbpID,
                        address: requestorAddr
                    )
                } else {
                    fwdPayload = NBPBuilder.rewriteFunction(rawPayload, to: NBPConstants.fwdReq) ?? rawPayload
                }
                let src = AppleTalkAddress(
                    network: egress.address.network != 0 ? egress.address.network : ingress.address.network,
                    node: egress.address.node != 0 ? egress.address.node : ingress.address.node,
                    socket: NBPConstants.nisSocket
                )
                let dst = AppleTalkAddress(network: range.start, node: 0x00, socket: NBPConstants.nisSocket)
                let fwdDDP = DDPDatagram(
                    source: src,
                    destination: dst,
                    protocolType: DDPConstants.protocolNBP,
                    payload: fwdPayload,
                    hopCount: 1
                )
                let target: RouterPortDeliveryTarget = route.nextIR.map { .unicast($0) } ?? .unicast(dst)
                await transmit(fwdDDP, outPort: route.portID, target: target)
            }
        }
    }

    /// Converts an NBP Forward Request (`FwdReq`, function 4) into a local `LkUp` (function 2)
    /// on `egressPortID` per *Inside AppleTalk, 2nd Ed.*, Ch. 8 pp. 8-19–8-20, re-verifying
    /// cross-port isolation as defense-in-depth when `ingressPortID != egressPortID`.
    private func handleNBPForwardRequest(
        id nbpID: UInt8,
        tuple: NBPTuple,
        rawPayload: Data,
        sourceNetwork: UInt16,
        destinationNetwork: UInt16,
        ingressPortID: String,
        egressPortID: String
    ) async {
        if ingressPortID != egressPortID {
            guard let ingress = activePorts[ingressPortID],
                  let egress = activePorts[egressPortID],
                  let route = routingTable.lookup(network: destinationNetwork),
                  isCrossPortFlowAllowed(
                    ingress: ingress,
                    egress: egress,
                    destinationRoute: route,
                    sourceNetwork: sourceNetwork,
                    nbpRequestorNetwork: tuple.network
                  ) else {
                recordDrop(on: ingressPortID)
                return
            }
        }
        guard let lkUpPayload = NBPBuilder.rewriteFunction(rawPayload, to: NBPConstants.lookup) else { return }
        await sendNBPLookup(payload: lkUpPayload, zone: tuple.zone, outPort: egressPortID)
    }

    /// Transmit an NBP `LkUp` broadcast/zone-multicast out `portID`.
    ///
    /// - Extended Ethernet ports (`isExtended == true`): sets `destNet = 0x0000` and addresses
    ///   the ELAP zone multicast MAC (`09-00-07-00-00-<hash>`; *Inside AppleTalk* Ch. 8 p. 8-19).
    /// - Non-extended LocalTalk ports (`isExtended == false`, TashTalk / LToUDP): sets
    ///   `destNet = portNetwork` (non-zero when seeded) and always emits **Extended/Long DDP**
    ///   (`isShortHeader = false`, `lapType = 0x02`) so ImageWriter II/LQ LocalTalk Option cards
    ///   properly reply to the NBP tuple's requester address rather than the router's LLAP source
    ///   node (`lampmerchant/tashrouter PR #2`; *Inside AppleTalk* Ch. 4 p. 4-15, Ch. 8 p. 8-20).
    private func sendNBPLookup(payload: Data, zone: String, outPort portID: String) async {
        guard let egress = activePorts[portID] else { return }
        let destNet: UInt16 = egress.port.isExtended
            ? 0
            : (egress.networkRange?.start ?? egress.address.network)
        let target: RouterPortDeliveryTarget = (egress.port.isExtended && egress.port.supportsMulticast && !zone.isEmpty && zone != "*")
            ? .zoneMulticast(zone)
            : .broadcast

        let lkUpDDP = DDPDatagram(
            source: AppleTalkAddress(network: egress.address.network, node: egress.address.node, socket: NBPConstants.nisSocket),
            destination: AppleTalkAddress(network: destNet, node: 0xFF, socket: NBPConstants.nisSocket),
            protocolType: DDPConstants.protocolNBP,
            payload: payload,
            hopCount: 1,
            checksum: 0,
            isShortHeader: false
        )
        await transmit(lkUpDDP, outPort: portID, target: target)

        // EtherTalk Phase 1 transition leg: when enabled on an extended Ethernet port, also
        // broadcast LkUp over Ethernet II 0x809B (dstNet = port's net, dstNode = 0xFF) if the
        // queried zone matches the port's Phase 1 default zone (or wildcard "*").
        if egress.port.isExtended && egress.port.phase1TransitionEnabled {
            let portDefaultZone: String? = {
                if let range = egress.networkRange, let entry = zit.entry(for: range) {
                    return entry.effectiveDefaultZone
                }
                return egress.port.config.effectiveDefaultZone
            }()
            let matchesDefaultZone = zone.isEmpty || zone == "*"
                || portDefaultZone.map { AppleTalkNameCodec.equalsCaseInsensitive($0, zone) } == true
            if matchesDefaultZone {
                let p1LkUpDDP = DDPDatagram(
                    source: AppleTalkAddress(network: egress.address.network, node: egress.address.node, socket: NBPConstants.nisSocket),
                    destination: AppleTalkAddress(network: egress.address.network, node: 0xFF, socket: NBPConstants.nisSocket),
                    protocolType: DDPConstants.protocolNBP,
                    payload: payload,
                    hopCount: 1
                )
                await transmit(p1LkUpDDP, outPort: portID, target: .phase1Broadcast)
            }
        }
    }

    // MARK: - AEP Echoer (Socket 4, Inside AppleTalk Ch. 6)

    private func handleAEPSocket(_ packet: IncomingRouterPacket, effectivePortID: String) async {
        let ddp = packet.datagram
        guard ddp.protocolType == AEPConstants.protocolType,
              ddp.source.node != 0, ddp.source.node != 0xFF,
              ddp.source.socket != 0, ddp.source.socket != 0xFF,
              let replyPayload = AEPPacketBuilder.buildReplyFromRequest(ddp.payload),
              let ingress = activePorts[packet.portID] else {
            return
        }
        let addressedPort = activePorts[effectivePortID] ?? ingress
        let reply = DDPDatagram(
            source: AppleTalkAddress(network: addressedPort.address.network, node: addressedPort.address.node, socket: AEPConstants.echoerSocket),
            destination: ddp.source,
            protocolType: AEPConstants.protocolType,
            payload: replyPayload
        )
        await sendReply(
            reply,
            to: ddp.source,
            preferredPort: packet.portID,
            sourceLink: packet.sourceLinkAddress,
            preferPhase1Frame: packet.isPhase1Frame
        )
    }

    private func sendReply(
        _ reply: DDPDatagram,
        to destination: AppleTalkAddress,
        preferredPort: String,
        sourceLink: [UInt8]?,
        preferPhase1Frame: Bool = false
    ) async {
        let directTarget: RouterPortDeliveryTarget = {
            if preferPhase1Frame, let srcLink = sourceLink {
                return .phase1DirectLink(mac: srcLink, node: destination.node)
            }
            return sourceLink.map { .directLink($0) } ?? .unicast(destination)
        }()

        if activePorts[preferredPort]?.port.config.kind.isExterior == true {
            // Only back to the peer that asked: traffic never goes from one exterior port to another.
            guard takeBytes(reply.payload.count, forAnswersTo: preferredPort) else {
                recordDrop(on: preferredPort)
                return
            }
            await transmit(reply, outPort: preferredPort, target: directTarget)
            return
        }
        if let ingress = activePorts[preferredPort],
           let range = ingress.networkRange,
           (range.contains(destination.network) || destination.network == 0 || (0xFF00...0xFFFE).contains(destination.network)) {
            await transmit(reply, outPort: preferredPort, target: directTarget)
            return
        }
        if let route = routingTable.lookup(network: destination.network) {
            let target: RouterPortDeliveryTarget = route.nextIR.map { .unicast($0) } ?? .unicast(destination)
            await transmit(reply, outPort: route.portID, target: target)
        } else {
            await transmit(reply, outPort: preferredPort, target: directTarget)
        }
    }

    // MARK: - Limits for Exterior Peers

    /// Networks behind one port that a lookup in one zone is forwarded to.
    static let maxForwardedLookups = 256

    /// What a peer outside may make this router do, refilled with time. A small request can have a large answer,
    /// and the router serves all its ports one after another.
    struct AnswerAllowance {
        static let requestBurst = 100.0, requestRate = 25.0
        /// As for the zone lists of the AURP session itself.
        static let byteBurst = 524_288.0, byteRate = 65_536.0
        /// Counted for each packet besides its contents: headers and the work to send it.
        static let packetBytes = 64.0

        private var requests = requestBurst
        private var bytes = byteBurst
        private var refilled = ContinuousClock.now

        var bytesLeft: Int { Int(max(0, bytes)) }

        mutating func refill(now: ContinuousClock.Instant) {
            let elapsed = max(0, (now - refilled) / .seconds(1))
            refilled = now
            requests = min(Self.requestBurst, requests + elapsed * Self.requestRate)
            bytes = min(Self.byteBurst, bytes + elapsed * Self.byteRate)
        }

        mutating func takeRequest() -> Bool {
            guard requests >= 1 else { return false }
            requests -= 1
            return true
        }

        mutating func takeBytes(_ count: Int) -> Bool {
            guard bytes > 0 else { return false }
            bytes -= Double(count) + Self.packetBytes
            return true
        }
    }

    /// Calls `body` with the refilled allowance of an exterior port, or returns `unlimited` for a local one.
    private func withAllowance<T>(of portID: String, unlimited: T, _ body: (inout AnswerAllowance) -> T) -> T {
        guard activePorts[portID]?.port.config.kind.isExterior == true else { return unlimited }
        answerAllowances[portID, default: AnswerAllowance()].refill(now: .now)
        return body(&answerAllowances[portID, default: AnswerAllowance()])
    }

    private func takeRequest(from portID: String) -> Bool {
        withAllowance(of: portID, unlimited: true) { $0.takeRequest() }
    }

    private func takeBytes(_ count: Int, forAnswersTo portID: String) -> Bool {
        withAllowance(of: portID, unlimited: true) { $0.takeBytes(count) }
    }

    private func bytesLeft(forAnswersTo portID: String) -> Int {
        withAllowance(of: portID, unlimited: .max) { $0.bytesLeft }
    }

    /// Token bucket bounding how often an already-seeded interior port runs the RTMP Data route
    /// merge. A conforming router re-broadcasts its full RTMP Data roughly every 10 s, with a few
    /// triggered updates during convergence (*Inside AppleTalk, 2nd Ed.*, Ch. 5, "Routing Table
    /// Maintenance Protocol"). Each accepted packet re-merges the sender's tuples and, when an AURP
    /// tunnel is present, snapshots and diffs the whole routing table to push indirect-route
    /// changes outward — O(table) work a single small packet can drive. The burst absorbs legitimate
    /// convergence while a node spamming RTMP Data on the cable is capped: dropped packets cost
    /// nothing because RTMP is periodic soft state that the sender re-delivers 10 s later.
    struct RTMPDataAllowance {
        static let burst = 20.0, rate = 10.0
        private var tokens = burst
        private var refilled = ContinuousClock.now

        mutating func take(now: ContinuousClock.Instant) -> Bool {
            let elapsed = max(0, (now - refilled) / .seconds(1))
            refilled = now
            tokens = min(Self.burst, tokens + elapsed * Self.rate)
            guard tokens >= 1 else { return false }
            tokens -= 1
            return true
        }
    }

    /// Per-port RTMP Data route-merge allowances, for already-seeded interior ports only.
    private var rtmpDataAllowances: [String: RTMPDataAllowance] = [:]

    /// Whether this port may run another RTMP Data route merge now, or should drop the packet.
    private func takeRTMPDataMerge(on portID: String) -> Bool {
        rtmpDataAllowances[portID, default: RTMPDataAllowance()].take(now: .now)
    }

    // MARK: - Exterior Routing Integration (AURP & P2P)

    /// Computes routes and zones eligible for exterior advertisement to `destPortID`.
    ///
    /// Security, GlobalTalk-isolation, and RFC 1504 invariants:
    /// - **Unconditionally forbids all exterior-to-exterior route re-advertisement**
    ///   (`.p2p <-> .p2p`, `.p2p <-> .aurp`, and `.aurp <-> .aurp`). AfterTalk bridges local
    ///   non-exterior LAN ports <-> each exterior peer, never exterior <-> exterior.
    /// - Exports local non-exterior LAN routes to an exterior port iff `destPolicy.allowLocalLANBridge == true`.
    /// - **Strict directly-connected-LAN-only guard for `.p2p` exterior ports:** when
    ///   `destKind == .p2p`, **ONLY** directly connected local segments (`entry.distance == 0 &&
    ///   entry.nextIR == nil` per *Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-8–5-9, Fig. 5-3) are
    ///   exported. Indirect routes (`distance >= 1` or `nextIR != nil`) learned via RTMP from an
    ///   external router on the same LAN (e.g., Apple Internet Router 3.0 or `jrouter` on GlobalTalk)
    ///   are never leaked to P2P peers.
    /// - **AURP exterior ports (`.aurp`)** preserve RFC 1504 multi-hop export of local RTMP routes
    ///   (incrementing hop distance by `+1`: directly connected `0 -> 1`, 1-hop `1 -> 2`, and
    ///   omitting routes that would reach `>= RTMPConstants.maxDistance` (`15`)).
    /// - Fails closed when `destPortID` is unknown and no fallback kind is supplied (e.g. during
    ///   `port.open()` before `activePorts[port.id]` is registered, callers pass `fallbackKind`
    ///   and `fallbackPolicy` so initial route sync enforces the exact same isolation rules).
    internal func exportRoutesAndZones(
        forDestinationPort destPortID: String,
        fallbackKind: RouterPortKind? = nil,
        fallbackPolicy: PortForwardingPolicy? = nil
    ) -> (routes: [AURPRouteTuple], zones: [UInt16: [String]]) {
        let destActive = activePorts[destPortID]
        guard let destKind = destActive?.port.config.kind ?? fallbackKind else {
            return ([], [:])
        }
        let destPolicy = destActive?.policy ?? fallbackPolicy ?? .unrestricted
        let destIsExterior = destKind.isExterior

        var routes: [AURPRouteTuple] = []
        var zones: [UInt16: [String]] = [:]
        for entry in routingTable.entries where entry.portID != destPortID && !entry.state.isBad && entry.distance < RTMPConstants.maxDistance {
            guard let srcActive = activePorts[entry.portID] else { continue }
            let srcKind = srcActive.port.config.kind
            let srcIsExterior = srcKind.isExterior

            if destIsExterior && srcIsExterior {
                // Unconditionally forbid ALL exterior-to-exterior route re-advertisement
                // (.p2p <-> .p2p, .p2p <-> .aurp, and .aurp <-> .aurp).
                continue
            }
            if destIsExterior && !srcIsExterior && !destPolicy.allowLocalLANBridge {
                continue
            }
            // P2P GlobalTalk / multi-router isolation (Inside AppleTalk 2nd Ed., Ch. 5 pp. 5-8..5-9,
            // Fig. 5-3): P2P Local LAN Bridging exports ONLY directly connected local segments
            // (distance == 0 && nextIR == nil), never indirect routes learned via RTMP from an
            // external router such as Apple Internet Router or jrouter.
            if destKind == .p2p && !isDirectlyConnectedLocalRoute(entry) {
                continue
            }

            // RFC 1504 / Inside AppleTalk Ch. 5: increment hop count by 1 when exporting across
            // an exterior tunnel (distance 0 -> 1, distance 1 -> 2), and omit routes reaching >= 15.
            let advertisedDistance = entry.distance + 1
            guard advertisedDistance < RTMPConstants.maxDistance else {
                continue
            }

            routes.append(AURPRouteTuple(
                rangeStart: entry.networkRange.start,
                rangeEnd: entry.networkRange.end,
                isExtended: entry.isExtended,
                distance: advertisedDistance
            ))
            let localZones = zit.localZones(for: entry.networkRange)
            if !localZones.isEmpty {
                zones[entry.networkRange.start] = localZones
            }
        }
        return (routes, zones)
    }

    /// The networks, by the start of their range, that a sender on `portID` may hear about, or
    /// `nil` for all of them on a local port.
    ///
    /// An outside peer may ask this router directly with an RTMP or ZIP request, and must not get
    /// more from the answer than from the routes it is sent: its own networks and those of
    /// ``exportRoutesAndZones(forDestinationPort:fallbackKind:fallbackPolicy:)``
    /// (docs/P2P_PROTOCOL.md section 7.3, invariants 1 and 2).
    private func networksVisible(toPort portID: String) -> Set<UInt16>? {
        guard let port = activePorts[portID]?.port, port.config.kind.isExterior else { return nil }
        let own = routingTable.entries.filter { $0.portID == portID }.map(\.networkRange.start)
        return Set(own).union(exportRoutesAndZones(forDestinationPort: portID).routes.map(\.rangeStart))
    }

    private func handleExteriorEvent(_ event: ExteriorPortRoutingEvent) async {
        switch event {
        case .routesSynced(let portID, let routes, let zonesByNet):
            let tableBefore = routingTable.entries
            let known = exteriorReports[portID] ?? [:]
            exteriorReports[portID] = Dictionary(
                routes.map { ($0.rangeStart, ExteriorReport(route: $0, zones: zonesByNet[$0.rangeStart])) },
                uniquingKeysWith: { _, last in last }
            )
            let oldRanges = Set(routingTable.entries.filter { $0.portID == portID }.map(\.networkRange))
            var newRanges = Set<AppleTalkNetworkRange>()
            for route in routes {
                let range = AppleTalkNetworkRange(start: route.rangeStart, end: route.rangeEnd)
                newRanges.insert(range)
                // Most of a peer's table is the same as before.
                if known[route.rangeStart] == ExteriorReport(route: route, zones: zonesByNet[route.rangeStart]),
                   routingTable.entry(forExactRange: range)?.portID == portID { continue }
                installExteriorRoute(route, portID: portID, zones: zonesByNet[route.rangeStart])
            }
            for stale in oldRanges.subtracting(newRanges) {
                withdrawExteriorRoute(range: stale, portID: portID)
            }
            restoreExteriorRoutes()
            if var active = activePorts[portID] {
                active.isSeeded = !routes.isEmpty
                activePorts[portID] = active
            }
            if routingTable.entries != tableBefore { await broadcastRTMPDataAllPorts() }

        case .routeEvents(let portID, let events, let zonesByNet):
            var routesChanged = false
            for ev in events {
                guard let route = ev.route else { continue }
                let range = AppleTalkNetworkRange(start: route.rangeStart, end: route.rangeEnd)
                switch ev.eventCode {
                case .netAdded, .netDistChange:
                    exteriorReports[portID, default: [:]][route.rangeStart] = ExteriorReport(
                        route: route,
                        zones: zonesByNet[route.rangeStart] ?? exteriorReports[portID]?[route.rangeStart]?.zones
                    )
                    installExteriorRoute(route, portID: portID, zones: zonesByNet[route.rangeStart])
                    routesChanged = true
                case .netDeleted, .netRouteChange:
                    // RFC 1504 p. 36 & AIR 3.0.1 CODE:1 `0x628c` (`09-appletalk-core-aurp.md` §3.4):
                    // `NRC` (event code 3, `.netRouteChange`) deletes the route from the peer.
                    exteriorReports[portID]?.removeValue(forKey: route.rangeStart)
                    withdrawExteriorRoute(range: range, portID: portID)
                    routesChanged = true
                case .netZoneChange:
                    guard let zones = zonesByNet[route.rangeStart], !zones.isEmpty else { break }
                    exteriorReports[portID]?[route.rangeStart]?.zones = zones
                    if routingTable.entry(forExactRange: range)?.portID == portID {
                        zit.setCompleteZones(for: range, zones: zones)
                    }
                case .null:
                    break
                }
            }
            if routesChanged {
                restoreExteriorRoutes()
                await broadcastRTMPDataAllPorts()
            }

        case .peerDisconnected(let portID):
            exteriorReports.removeValue(forKey: portID)
            let removed = routingTable.removeRoutes(forPort: portID)
            for range in removed {
                zit.removeNetwork(range)
            }
            if var active = activePorts[portID] {
                active.isSeeded = false
                activePorts[portID] = active
            }
            if restoreExteriorRoutes() { await broadcastRTMPDataAllPorts() }
        }
    }

    /// Installs the routes that exterior peers offer to networks which no longer have a usable one.
    ///
    /// The table holds one route per network, so an offer that is not the shortest is refused or
    /// replaced (*Inside AppleTalk, 2nd Ed.*, Ch. 5, p. 5-25). An RTMP router offers its table
    /// again after ten seconds, but an AURP or P2P peer sends only what changes (RFC 1504, Routing
    /// Information Update packets), so what it offered last is kept in ``exteriorReports``.
    /// - Returns: Whether a route was installed.
    @discardableResult
    private func restoreExteriorRoutes() -> Bool {
        guard exteriorReports.contains(where: { !$0.value.isEmpty }) else { return false }
        let usable = Set(routingTable.entries.lazy.filter { !$0.state.isBad }.map(\.networkRange))
        let offers = portOrder
            .filter { activePorts[$0] != nil }
            .flatMap { portID in (exteriorReports[portID] ?? [:]).values.map { (portID: portID, report: $0) } }
            .filter { !usable.contains(AppleTalkNetworkRange(start: $0.report.route.rangeStart, end: $0.report.route.rangeEnd)) }
            .sorted { ($0.report.route.distance, $0.report.route.rangeStart) < ($1.report.route.distance, $1.report.route.rangeStart) }
        var restored = false
        for (portID, report) in offers {
            let range = AppleTalkNetworkRange(start: report.route.rangeStart, end: report.route.rangeEnd)
            // The nearest offer comes first.
            if let entry = routingTable.entry(forExactRange: range), !entry.state.isBad { continue }
            installExteriorRoute(report.route, portID: portID, zones: report.zones)
            if routingTable.entry(forExactRange: range)?.portID == portID { restored = true }
        }
        return restored
    }

    /// Installs a route advertised by an exterior peer, and its zones only if the routing table
    /// accepted the route for that port. The table refuses ranges that are directly connected,
    /// overlap another range or are already routed on a local cable; their zones belong to
    /// whoever owns the range.
    private func installExteriorRoute(_ route: AURPRouteTuple, portID: String, zones: [String]?) {
        let range = AppleTalkNetworkRange(start: route.rangeStart, end: route.rangeEnd)
        let delta = routingTable.upsertExteriorRoute(
            range: range,
            distance: route.distance,
            portID: portID,
            isExtended: route.isExtended
        )
        for removed in delta.removed {
            zit.removeNetwork(removed)
        }
        guard routingTable.entry(forExactRange: range)?.portID == portID else { return }
        if let zones, !zones.isEmpty {
            zit.setCompleteZones(for: range, zones: zones)
        } else {
            zit.ensureNetwork(range)
        }
    }

    /// Removes a route withdrawn by an exterior peer, and its zones only if it was that peer's.
    private func withdrawExteriorRoute(range: AppleTalkNetworkRange, portID: String) {
        for removed in routingTable.removeExteriorRoute(range: range, portID: portID).removed {
            zit.removeNetwork(removed)
        }
    }

    /// Pushes a directly-connected local segment addition or zone update (`NA` / `NZC`, RFC 1504
    /// §5.1) to eligible exterior ports (`.p2p` and `.aurp`) whose `allowLocalLANBridge == true`.
    ///
    /// Strictly verifies that `portID` is a non-exterior local port AND that the routing table
    /// entry for `range` is directly connected (`distance == 0 && nextIR == nil` per *Inside
    /// AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-8–5-9, Fig. 5-3). Indirect RTMP routes learned from an
    /// external LAN router (e.g., Apple Internet Router / GlobalTalk) never trigger this method.
    private func pushExteriorLocalSegmentUpdate(
        for range: AppleTalkNetworkRange,
        portID: String,
        isExtended: Bool,
        eventCode: AURPEventCode
    ) async {
        guard let srcActive = activePorts[portID],
              !srcActive.port.config.kind.isExterior,
              let route = routingTable.lookup(network: range.start),
              route.portID == portID,
              route.distance == 0,
              route.nextIR == nil else {
            return
        }

        let tuple = AURPRouteTuple(
            rangeStart: range.start,
            rangeEnd: range.end,
            isExtended: isExtended,
            distance: 1
        )
        let event = AURPEventTuple(eventCode: eventCode, route: tuple)

        for active in activePorts.values where active.port.config.kind.isExterior {
            guard active.policy.allowLocalLANBridge else { continue }
            await active.port.pushExteriorUpdate([event])
        }
    }

    /// Tells AURP peers about RTMP routes that appeared, changed distance or went away since `before`.
    ///
    /// A peer gets the whole table only when it connects, and only changes after that (RFC 1504,
    /// Routing Information Update packets). P2P peers never get indirect routes; see
    /// ``exportRoutesAndZones(forDestinationPort:fallbackKind:fallbackPolicy:)``.
    private func pushIndirectRouteChanges(since before: [RouteEntry]) async {
        /// Whether peers hear about this route. They keep a `Bad` one until it is deleted.
        func isExportable(_ entry: RouteEntry) -> Bool {
            guard let kind = activePorts[entry.portID]?.port.config.kind, !kind.isExterior else { return false }
            return entry.distance + 1 < RTMPConstants.maxDistance
        }
        var known: [AppleTalkNetworkRange: RouteEntry] = [:]
        for entry in before where isExportable(entry) { known[entry.networkRange] = entry }

        var distanceChanged: [UInt16] = []
        for entry in routingTable.entries where isExportable(entry) {
            guard let old = known.removeValue(forKey: entry.networkRange) else {
                // Announced once its zones are known: the peer asks for them right away.
                unannouncedNetworks.insert(entry.networkRange.start)
                continue
            }
            if old.distance != entry.distance { distanceChanged.append(entry.networkRange.start) }
        }
        let ready = unannouncedNetworks.filter { zit.entry(forNetworkStart: $0)?.isComplete == true }
        unannouncedNetworks.subtract(ready)
        let deleted = known.values.filter { unannouncedNetworks.remove($0.networkRange.start) == nil }

        await pushExteriorDeletion(for: deleted, sourcePortIsExterior: false)
        await pushIndirectRoutes(distanceChanged.filter { !unannouncedNetworks.contains($0) }, eventCode: .netDistChange)
        await pushIndirectRoutes(ready.sorted(), eventCode: .netAdded)
    }

    /// Pushes the routes for `networks` (start numbers) to each AURP peer that may have them, with
    /// the same rules as the full exchange.
    private func pushIndirectRoutes(_ networks: [UInt16], eventCode: AURPEventCode) async {
        guard !networks.isEmpty else { return }
        let wanted = Set(networks)
        for active in activePorts.values where active.port.config.kind == .aurp {
            let events = exportRoutesAndZones(forDestinationPort: active.port.id).routes
                .filter { wanted.contains($0.rangeStart) }
                .map { AURPEventTuple(eventCode: eventCode, route: $0) }
            guard !events.isEmpty else { continue }
            await active.port.pushExteriorUpdate(events)
        }
    }

    // MARK: - Cable Ranges

    /// Whether a cable may have this range: network 0 means "unknown" and 0xFF00 to 0xFFFE is the
    /// startup range (Inside AppleTalk Ch. 4 p. 4-6 & Ch. 5 p. 5-24), so a crafted packet cannot
    /// seed them.
    private static func isAssignableRange(_ range: AppleTalkNetworkRange) -> Bool {
        range.start >= 1 && range.start <= range.end && range.end <= 0xFEFF
    }

    /// Makes `range`, configured or learned from another router, the directly connected cable of
    /// `portID`. Learned routes that it replaces go, with their zones.
    ///
    /// This does not suspend, so that two packets that teach the same port cannot interleave.
    /// - Returns: False, with nothing changed, if another port's cable overlaps the range.
    private func connectCable(_ range: AppleTalkNetworkRange, portID: String, isExtended: Bool) -> Bool {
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

    /// Pushes route-deletion (`ND`) exterior update events to eligible exterior ports while
    /// enforcing exterior-to-exterior and P2P directly-connected-LAN-only isolation.
    ///
    /// - Never propagates deletions originating from an exterior port (`sourcePortIsExterior == true`)
    ///   to other exterior ports, because exterior routes are never re-advertised across exterior ports.
    /// - For `.p2p` exterior ports: requires `allowLocalLANBridge == true` AND filters strictly to
    ///   directly connected local segments (`entry.distance == 0 && entry.nextIR == nil` per
    ///   *Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-8–5-9, Fig. 5-3), so indirect RTMP routes
    ///   (e.g., GlobalTalk routes learned via Apple Internet Router) never trigger `pushExteriorUpdate`
    ///   on `.p2p` ports when added, updated, or aged out.
    /// - For `.aurp` exterior ports: preserves RFC 1504 `ND` notifications for local non-exterior
    ///   routes (both direct and indirect) when `allowLocalLANBridge == true`.
    private func pushExteriorDeletion(
        for deletedEntries: [RouteEntry],
        sourcePortIsExterior: Bool
    ) async {
        // Exterior-to-exterior routes are never exported, so never push their withdrawals to other exterior ports.
        guard !sourcePortIsExterior, !deletedEntries.isEmpty else { return }

        for active in activePorts.values where active.port.config.kind.isExterior {
            guard active.policy.allowLocalLANBridge else { continue }
            let destKind = active.port.config.kind
            let eligibleEntries: [RouteEntry]
            if destKind == .p2p {
                // P2P ports only ever receive directly connected local segments (distance == 0 && nextIR == nil).
                eligibleEntries = deletedEntries.filter { $0.distance == 0 && $0.nextIR == nil }
            } else {
                eligibleEntries = deletedEntries
            }
            guard !eligibleEntries.isEmpty else { continue }
            let events = eligibleEntries.map { entry in
                AURPEventTuple(
                    eventCode: .netDeleted,
                    route: AURPRouteTuple(
                        rangeStart: entry.networkRange.start,
                        rangeEnd: entry.networkRange.end,
                        isExtended: entry.isExtended,
                        distance: 0
                    )
                )
            }
            await active.port.pushExteriorUpdate(events)
        }
    }
}
