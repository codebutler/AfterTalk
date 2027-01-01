// AppleTalkRouter+RTMP.swift
// AppleTalkRouter

import Foundation
import Logging
import AppleTalkCore

/// Exchanges routes with other routers (*Inside AppleTalk, 2nd Ed.*, Ch. 5).
extension AppleTalkRouter {
    // MARK: - RTMP Engine (Socket 1, Inside AppleTalk Ch. 5)

    func handleRTMPSocket(_ packet: IncomingRouterPacket, effectivePortID: String) async {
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
            //
            // Copy-on-write keeps this snapshot O(1) until `processRTMPData` (or the exterior-route
            // restore below) actually mutates the table, so a replayed RTMP Data broadcast that
            // changes nothing never pays for it, and the O(table) indirect-route diff below is skipped
            // only when nothing changed. That bounds the work a node flooding RTMP Data on a seeded
            // cable can drive (replaces an earlier per-packet rate cap that could drop the tail of a
            // legitimate multi-packet broadcast). The diff still runs whenever the merge modified a
            // route (including an equal-cost change of its source port) or the restore installed an
            // exterior offer, so AURP tunnel peers never miss a Network Added/Deleted during failover.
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
            let restoredRoutes = restoreExteriorRoutes()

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
            if hasTunnels && (!delta.isEmpty || restoredRoutes) {
                await pushIndirectRouteChanges(since: before)
            }
        }
    }

    func broadcastRTMPDataAllPorts() async {
        for portID in portOrder {
            await broadcastRTMPData(outPort: portID)
        }
    }

    func broadcastRTMPData(outPort portID: String) async {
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

    func performValidityAging() async {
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
}
