// AppleTalkRouter+Snapshots.swift
// AppleTalkRouter

import Foundation
public import AppleTalkCore

/// What the router looks like from outside, for `aft`, the app and tests.
extension AppleTalkRouter {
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
                localDeliveredPackets: active.localDeliveredPackets,
                problem: portProblems[id]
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
}
