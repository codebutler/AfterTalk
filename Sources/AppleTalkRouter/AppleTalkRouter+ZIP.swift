// AppleTalkRouter+ZIP.swift
// AppleTalkRouter

import Foundation
import AppleTalkCore

/// Learns and answers which zones each network has (*Inside AppleTalk, 2nd Ed.*, Ch. 8).
extension AppleTalkRouter {
    // MARK: - ZIP Engine (Socket 6, Inside AppleTalk Ch. 8)

    func handleZIPSocket(_ packet: IncomingRouterPacket, effectivePortID: String) async {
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

    func sendPendingZIPQueries() async {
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

    func sendZIPQuery(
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
}
