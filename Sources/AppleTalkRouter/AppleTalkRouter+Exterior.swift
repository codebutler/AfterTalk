// AppleTalkRouter+Exterior.swift
// AppleTalkRouter

import Foundation
import AppleTalkCore

/// Trades routes with the routers at the other end of AURP and P2P tunnels.
extension AppleTalkRouter {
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
    func networksVisible(toPort portID: String) -> Set<UInt16>? {
        guard let port = activePorts[portID]?.port, port.config.kind.isExterior else { return nil }
        let own = routingTable.entries.filter { $0.portID == portID }.map(\.networkRange.start)
        return Set(own).union(exportRoutesAndZones(forDestinationPort: portID).routes.map(\.rangeStart))
    }

    func handleExteriorEvent(_ event: ExteriorPortRoutingEvent) async {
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

        case .problemChanged(let portID, let problem):
            portProblems[portID] = problem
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
    func restoreExteriorRoutes() -> Bool {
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
    func pushExteriorLocalSegmentUpdate(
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
    func pushExteriorDeletion(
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

    /// Tells AURP peers about RTMP routes that appeared, changed distance or went away since `before`.
    ///
    /// A peer gets the whole table only when it connects, and only changes after that (RFC 1504,
    /// Routing Information Update packets). P2P peers never get indirect routes; see
    /// ``exportRoutesAndZones(forDestinationPort:fallbackKind:fallbackPolicy:)``.
    func pushIndirectRouteChanges(since before: [RouteEntry]) async {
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
    func pushIndirectRoutes(_ networks: [UInt16], eventCode: AURPEventCode) async {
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
}
