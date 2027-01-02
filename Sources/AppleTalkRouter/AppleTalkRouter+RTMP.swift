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

        if ddp.protocolType == RTMPConstants.requestProtocolType, let function = ddp.payload.first {
            await answerRTMPRequest(
                function, in: packet, ingress: ingress, addressedPort: activePorts[effectivePortID] ?? ingress
            )
        } else if ddp.protocolType == RTMPConstants.dataProtocolType,
                  let rtmp = RTMPParser.parseDataPacket(ddp.payload) {
            await handleRTMPData(rtmp, from: ingress)
        }
    }

    /// Answers an RTMP Request or a Route Data Request (DDP type 5).
    private func answerRTMPRequest(
        _ function: UInt8, in packet: IncomingRouterPacket, ingress: ActivePort, addressedPort: ActivePort
    ) async {
        guard addressedPort.isSeeded, let range = addressedPort.networkRange else { return }
        // An outside peer only learns about networks that are open to it.
        let visible = networksVisible(toPort: packet.portID)
        guard visible?.contains(range.start) != false, takeRequest(from: packet.portID) else { return }
        let replyAsPhase1 = !ingress.port.isExtended || packet.isPhase1Frame

        let payloads: [Data]
        switch function {
        case RTMPConstants.requestFunction:
            payloads = [
                replyAsPhase1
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
            ]

        case RTMPConstants.routeDataRequestSplitHorizon, RTMPConstants.routeDataRequestNoSplitHorizon:
            let zitSnapshot = zit
            let tuples = routingTable.tuplesForBroadcast(
                outPort: packet.portID,
                splitHorizon: function == RTMPConstants.routeDataRequestSplitHorizon,
                phase1NonExtended: packet.isPhase1Frame,
                zoneCountForRange: { zitSnapshot.localZones(for: $0).count }
            ).filter { visible?.contains($0.networkRange.start) != false }
            payloads = RTMPBuilder.dataPackets(
                routerNet: addressedPort.address.network,
                routerNode: addressedPort.address.node,
                portRange: replyAsPhase1
                    ? AppleTalkNetworkRange(start: addressedPort.address.network, end: addressedPort.address.network)
                    : range,
                isExtended: !replyAsPhase1,
                tuples: tuples
            )

        default:
            return
        }
        for payload in payloads {
            await answer(
                packet, from: addressedPort, socket: RTMPConstants.socket,
                protocolType: RTMPConstants.dataProtocolType, payload: payload
            )
        }
    }

    /// Learns routes, and the range of a cable that this router does not seed, from RTMP Data or a
    /// Response (DDP type 1).
    private func handleRTMPData(_ rtmp: RTMPDataPacket, from ingress: ActivePort) async {
        // Exterior ports (.aurp and .p2p) sync routes exclusively via their control channel
        // (AURP RI-Rsp/RI-Upd or P2P "ctrl" + NetworkNumberRemapper; docs/P2P_PROTOCOL.md §5.2).
        // Never accept raw RTMP Data broadcasts to seed or inject un-remapped routes on exterior ports.
        guard !ingress.port.config.kind.isExterior else { return }
        let portID = ingress.port.id
        let sender = rtmp.header.routerAddress
        // Ignore packets from ourselves
        if sender.network == ingress.address.network && sender.node == ingress.address.node { return }

        var joined: ActivePort?
        if !ingress.isSeeded {
            guard let port = joinCable(rtmp.header.networkRange, port: ingress) else { return }
            joined = port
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
        let delta = routingTable.processRTMPData(tuples: rtmp.tuples, fromPort: portID, sender: sender)
        for removed in delta.removed {
            zit.removeNetwork(removed)
        }
        for added in delta.added {
            zit.ensureNetwork(added)
        }
        let restoredRoutes = restoreExteriorRoutes()

        if let joined {
            await finishJoining(joined, header: rtmp.header)
        }
        if !delta.added.isEmpty {
            let target = AppleTalkAddress(network: sender.network, node: sender.node, socket: ZIPConstants.socket)
            await sendZIPQuery(for: delta.added.map(\.start), outPort: portID, target: .unicast(target))
        }
        if hasTunnels && (!delta.isEmpty || restoredRoutes) {
            await pushIndirectRouteChanges(since: before)
        }
    }

    /// Takes over the range that another router gave for the cable of `ingress`.
    ///
    /// This does not suspend, so neither a concurrent `GetNetInfoReply` nor a racing
    /// `completeSoftSeedFallbackIfNeeded` task can re-enter and seed the fallback conflict range.
    /// - Returns: The port with its range, or `nil` if it can't have that range.
    private func joinCable(_ range: AppleTalkNetworkRange, port ingress: ActivePort) -> ActivePort? {
        let portID = ingress.port.id
        guard Self.isAssignableRange(range) else { return nil }
        // Another router is on this cable, so this port must not seed a range of its own.
        softSeedTasks.removeValue(forKey: portID)?.cancel()
        guard connectCable(range, portID: portID, isExtended: ingress.port.isExtended) else { return nil }
        var joined = ingress
        joined.networkRange = range
        joined.isSeeded = true
        joined.joinedExistingRouter = true
        activePorts[portID] = joined
        return joined
    }

    /// Gets an address and the zones for a port that took its range from the router in `header`.
    func finishJoining(_ joined: ActivePort, header: RTMPDataHeader) async {
        let portID = joined.port.id
        let range = header.networkRange
        var active = joined
        if !range.contains(joined.address.network) {
            active = await moveIntoCable(range, port: joined, fallbackNode: 2) ?? joined
            // Any RTMP Data arriving while `updateAddress` was awaiting AARP may have
            // issued ZIP Queries using the old provisional startup address (0xFF00..0xFFFE),
            // whose replies are dropped once the port moves into the learned cable range.
            // Re-issue pending ZIP Queries immediately from the new routed address.
            await sendPendingZIPQueries()
        }
        routerLogger.info("Port '\(portID)' learned cable range \(range.start)-\(range.end) from router \(header.routerNet).\(header.routerNode)")
        await pushExteriorLocalSegmentUpdate(
            for: range,
            portID: portID,
            isExtended: active.port.isExtended,
            eventCode: .netAdded
        )
        await sendZIPQuery(for: [range.start], outPort: portID, target: .broadcast)
        if active.port.isExtended {
            await sendZIPGetNetInfoBootstrap(on: portID)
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

        let src = active.address(socket: RTMPConstants.socket)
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
