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
        if ddp.protocolType == DDPConstants.protocolATP {
            await answerATPZoneRequest(packet, ingress: ingress, addressedPort: addressedPort)
            return
        }
        guard ddp.protocolType == ZIPConstants.ddpProtocolType, let function = ddp.payload.first else { return }

        switch function {
        case ZIPConstants.getNetInfoRequest:
            await answerGetNetInfo(packet, ingress: ingress)
        case ZIPConstants.getNetInfoReply:
            await handleGetNetInfoReply(packet, ingress: ingress)
        case ZIPConstants.query:
            await answerZIPQuery(packet, addressedPort: addressedPort)
        case ZIPConstants.reply, ZIPConstants.extendedReply:
            await handleZIPReply(packet)
        default:
            break
        }
    }

    /// The zones to answer from: an outside peer only learns about networks that are open to it.
    private func zonesVisible(toPort portID: String) -> ZoneInformationTable {
        networksVisible(toPort: portID).map { zit.restricted(to: $0) } ?? zit
    }

    /// Answers GetMyZone (7), GetZoneList (8) and GetLocalZones (9), which come over ATP.
    ///
    /// Inside AppleTalk Ch. 8 p. 8-7: ATP ZIP requests may be addressed to any router port's ZIS;
    /// replies MUST stamp `addressedPort.address` so the client's ATP TCB matches `(sourceAddr, TID)`,
    /// and `GetLocalZones`/`GetMyZone` resolve the requestor's network range (not just ingress).
    private func answerATPZoneRequest(
        _ packet: IncomingRouterPacket, ingress: ActivePort, addressedPort: ActivePort
    ) async {
        let ddp = packet.datagram
        let requestorRange: AppleTalkNetworkRange?
        if ddp.source.network != 0, let srcRoute = routingTable.lookup(network: ddp.source.network) {
            requestorRange = srcRoute.networkRange
        } else {
            requestorRange = ingress.networkRange
        }
        guard let request = ZIPParser.parseATPQueryRequest(ddp.payload),
              let replyPayload = zonesVisible(toPort: packet.portID).buildATPZoneReply(
                function: request.function,
                transactionID: request.transactionID,
                startIndex: request.startIndex,
                portRange: requestorRange,
                isExtendedPort: ingress.port.isExtended && !packet.isPhase1Frame
              ) else {
            return
        }
        await answer(
            packet, from: addressedPort, socket: ZIPConstants.socket,
            protocolType: DDPConstants.protocolATP, payload: replyPayload
        )
    }

    /// Tells a Mac that starts up which networks and zone its cable has (Inside AppleTalk Ch. 8 p. 8-9, 8-16).
    private func answerGetNetInfo(_ packet: IncomingRouterPacket, ingress: ActivePort) async {
        let ddp = packet.datagram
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

        // If requestor's source network is neither in port range nor in startup range (0xFF00..0xFFFE)
        // and request was broadcast, reply must be broadcast; otherwise unicast (or direct MAC for startup range).
        let srcNet = ddp.source.network
        let inStartup = (0xFF00...0xFFFE).contains(srcNet)
        let mustBroadcast = !range.contains(srcNet) && !inStartup && packet.wasBroadcastOrMulticast

        let target: RouterPortDeliveryTarget = mustBroadcast
            ? .broadcast
            : (packet.sourceLinkAddress.map { .directLink($0) } ?? .unicast(ddp.source))
        let reply = DDPDatagram(
            source: ingress.address(socket: ZIPConstants.socket),
            destination: mustBroadcast
                ? AppleTalkAddress(network: 0, node: 0xFF, socket: ddp.source.socket)
                : ddp.source,
            protocolType: ZIPConstants.ddpProtocolType,
            payload: replyPayload
        )
        await transmit(reply, outPort: packet.portID, target: target)
    }

    /// Takes the range and default zone that another router gives for a cable this router does not seed.
    ///
    /// tashrouter #6 & Inside AppleTalk Ch. 8 p. 8-16:
    /// - Never mutate an authoritative `.seed` port from a `GetNetInfoReply` on the wire.
    /// - Only consume `GetNetInfoReply` when THIS port actually issued a `GetNetInfo`
    ///   bootstrap request (with empty NIL zone name); ignore unsolicited replies meant
    ///   for other booting Macs on the same cable.
    private func handleGetNetInfoReply(_ packet: IncomingRouterPacket, ingress: ActivePort) async {
        guard let reply = ZIPParser.parseGetNetInfoReply(packet.datagram.payload),
              ingress.port.config.seedMode != .seed,
              ingress.port.isExtended,
              ingress.pendingGetNetInfoRequest,
              reply.requestedZoneName.isEmpty,
              Self.isAssignableRange(reply.networkRange) else {
            return
        }
        softSeedTasks.removeValue(forKey: packet.portID)?.cancel()
        nonSeedBootstrapTasks.removeValue(forKey: packet.portID)?.cancel()

        let joinsCable = !ingress.isSeeded && !ingress.port.config.kind.isExterior
        if joinsCable, !connectCable(
            reply.networkRange, portID: packet.portID, isExtended: ingress.port.isExtended
        ) { return }

        // All of this is stored BEFORE awaiting anything, to avoid actor-reentrancy races with RTMP Data
        // or the soft-seed fallback timer.
        var updated = ingress
        if joinsCable {
            updated.networkRange = reply.networkRange
            updated.isSeeded = true
        }
        updated.joinedExistingRouter = true
        updated.pendingGetNetInfoRequest = false
        updated.learnedDefaultZoneFromGNI = (reply.effectiveZone != nil)
        activePorts[packet.portID] = updated
        if let defaultZone = reply.effectiveZone {
            zit.setDefaultZone(defaultZone, for: reply.networkRange)
            if reply.onlyOneZone {
                zit.setCompleteZones(for: reply.networkRange, zones: [defaultZone], defaultZone: defaultZone)
            }
        }

        if joinsCable {
            await finishJoining(updated, reply: reply)
        } else if reply.effectiveZone != nil {
            // The port had its range from RTMP Data already, so only the zones are new.
            if !reply.onlyOneZone {
                await sendZIPQuery(for: [reply.networkRange.start], outPort: packet.portID, target: .broadcast)
            }
            await pushExteriorLocalSegmentUpdate(
                for: reply.networkRange,
                portID: packet.portID,
                isExtended: updated.port.isExtended,
                eventCode: .netZoneChange
            )
        }
    }

    /// Gets an address and the other zones for a port that took its range from a GetNetInfo reply.
    func finishJoining(_ joined: ActivePort, reply: ZIPGetNetInfoReply) async {
        let portID = joined.port.id
        if !reply.networkRange.contains(joined.address.network) {
            _ = await moveIntoCable(reply.networkRange, port: joined, fallbackNode: 2)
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
            portID: portID,
            isExtended: joined.port.isExtended,
            eventCode: .netAdded
        )
        // Per Shiva FastPath / tashrouter #6, send a ZIP Query after GNI reply to finish
        // building the full ZIT for this cable range (especially when multiple zones exist).
        if reply.effectiveZone == nil || !reply.onlyOneZone {
            await sendZIPQuery(for: [reply.networkRange.start], outPort: portID, target: .broadcast)
        }
    }

    /// Tells another router the zones of the networks it asks for.
    private func answerZIPQuery(_ packet: IncomingRouterPacket, addressedPort: ActivePort) async {
        guard let queriedNets = ZIPParser.parseQuery(packet.datagram.payload) else { return }
        // Only routers send ZIP Queries. One on LocalTalk gets all zones of a network as well
        // (*Inside AppleTalk, 2nd Ed.*, Ch. 8 pp. 8-11–8-12); only Phase 1 knows just one.
        let pairs = zonesVisible(toPort: packet.portID).answerZIPQuery(
            for: queriedNets, singleZoneOnly: packet.isPhase1Frame, maxBytes: bytesLeft(forAnswersTo: packet.portID)
        )
        guard !pairs.isEmpty else { return }
        let payloads = ZIPBuilder.replyPackets(
            networkZones: pairs,
            allowExtendedReply: !packet.isPhase1Frame
        )
        for payload in payloads {
            await answer(
                packet, from: addressedPort, socket: ZIPConstants.socket,
                protocolType: ZIPConstants.ddpProtocolType, payload: payload
            )
        }
    }

    /// Stores the zones that another router gives for networks this router asked about.
    private func handleZIPReply(_ packet: IncomingRouterPacket) async {
        guard let received = ZIPParser.parseReply(packet.datagram.payload) else { return }
        // Anyone on any port can send a ZIP Reply. Only accept zones this router asked for
        // (*Inside AppleTalk, 2nd Ed.*, Ch. 8 p. 8-13), from the port and router it asked. The
        // zones of ranges it seeds itself are never asked for.
        let entries = received.entries.filter { isExpectedZIPReply(for: $0.network, in: packet) }
        guard !entries.isEmpty else { return }
        let affectedNets = Set(entries.map(\.network))

        // What the cables of this router had before.
        var zonesBefore: [String: (range: AppleTalkNetworkRange, isExtended: Bool, zones: [String])] = [:]
        for (portID, active) in activePorts where !active.port.config.kind.isExterior {
            if let range = active.networkRange, affectedNets.contains(range.start) {
                zonesBefore[portID] = (range, active.port.isExtended, zit.localZones(for: range))
            }
        }
        zit.ingestZIPReply(isExtended: received.isExtended, countField: received.countField, entries: entries)

        var announceable: [UInt16] = []
        for network in affectedNets where zit.entry(forNetworkStart: network)?.isComplete == true {
            pendingZIPQueries.removeValue(forKey: network)
            if unannouncedNetworks.remove(network) != nil { announceable.append(network) }
        }
        await pushIndirectRoutes(announceable, eventCode: .netAdded)
        // If this ZIP Reply updated the zone list for a directly connected local port
        // (distance == 0 && nextIR == nil), notify eligible exterior ports. Indirect routes
        // (e.g., GlobalTalk nets learned from an external AIR router) are NEVER included here.
        for (portID, before) in zonesBefore {
            let zones = zit.localZones(for: before.range)
            if zones != before.zones && !zones.isEmpty {
                await pushExteriorLocalSegmentUpdate(
                    for: before.range,
                    portID: portID,
                    isExtended: before.isExtended,
                    eventCode: .netZoneChange
                )
            }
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
                source: active.address(socket: ZIPConstants.socket),
                destination: destAddr,
                protocolType: ZIPConstants.ddpProtocolType,
                payload: ZIPBuilder.queryPacket(networks: Array(networks[start..<min(start + 255, networks.count)]))
            )
            await transmit(query, outPort: portID, target: target)
        }
    }
}
