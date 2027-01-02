// AppleTalkRouter+NBP.swift
// AppleTalkRouter

import Foundation
import AppleTalkCore

/// Sends name lookups to all networks of a zone (*Inside AppleTalk, 2nd Ed.*, Ch. 7 and Ch. 8).
extension AppleTalkRouter {
    // MARK: - NBP Router (Socket 2, Inside AppleTalk Ch. 7 & Ch. 8)

    func handleNBPSocket(_ packet: IncomingRouterPacket, effectivePortID: String) async {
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

        var targetZone = tuple.zone
        // "*" or "" is the zone of the ingress port (Inside AppleTalk Ch. 8 p. 8-19).
        let isOwnZone = targetZone.isEmpty || targetZone == "*"
        if isOwnZone {
            guard let range = ingress.networkRange, let entry = zit.entry(for: range), entry.isComplete,
                  let defaultZone = entry.effectiveDefaultZone else {
                await lookUpInUnknownZone(rawPayload, on: ingress, fromPhase1Frame: fromPhase1Frame)
                return
            }
            targetZone = defaultZone
        }

        /// The request with `function`, with the name of the zone in place of "*".
        func payload(_ function: UInt8) -> Data {
            guard isOwnZone else { return NBPBuilder.rewriteFunction(rawPayload, to: function) ?? rawPayload }
            let build = function == NBPConstants.lookup ? NBPBuilder.lookupPacket : NBPBuilder.forwardRequestPacket
            return build(
                tuple.object, tuple.type, targetZone, nbpID,
                AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
            )
        }

        var forwardedByPort: [String: Int] = [:]
        for range in zit.networks(inZone: targetZone) {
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
                await sendNBPLookup(payload: payload(NBPConstants.lookup), zone: targetZone, outPort: route.portID)
            } else {
                await sendNBPForwardRequest(
                    payload: payload(NBPConstants.fwdReq), to: range.start, route: route, ingress: ingress, egress: egress
                )
            }
        }
    }

    /// Looks for a name in "*" on the cable of `ingress` only, whose zone is not known.
    private func lookUpInUnknownZone(
        _ rawPayload: Data, on ingress: ActivePort, fromPhase1Frame: Bool
    ) async {
        guard let payload = NBPBuilder.rewriteFunction(rawPayload, to: NBPConstants.lookup) else { return }
        let lookup = DDPDatagram(
            source: ingress.address(socket: NBPConstants.nisSocket),
            destination: AppleTalkAddress(
                network: (ingress.port.isExtended && !fromPhase1Frame) ? 0 : ingress.address.network,
                node: 0xFF,
                socket: NBPConstants.nisSocket
            ),
            protocolType: DDPConstants.protocolNBP,
            payload: payload,
            hopCount: 1
        )
        await transmit(lookup, outPort: ingress.port.id, target: fromPhase1Frame ? .phase1Broadcast : .broadcast)
    }

    /// Asks a router at `network` (node 0x00, socket 2) to look for a name on its cable.
    private func sendNBPForwardRequest(
        payload: Data, to network: UInt16, route: RouteEntry, ingress: ActivePort, egress: ActivePort
    ) async {
        let destination = AppleTalkAddress(network: network, node: 0x00, socket: NBPConstants.nisSocket)
        let request = DDPDatagram(
            source: AppleTalkAddress(
                network: egress.address.network != 0 ? egress.address.network : ingress.address.network,
                node: egress.address.node != 0 ? egress.address.node : ingress.address.node,
                socket: NBPConstants.nisSocket
            ),
            destination: destination,
            protocolType: DDPConstants.protocolNBP,
            payload: payload,
            hopCount: 1
        )
        await transmit(request, outPort: route.portID, target: .unicast(route.nextIR ?? destination))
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
            source: egress.address(socket: NBPConstants.nisSocket),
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
                    source: egress.address(socket: NBPConstants.nisSocket),
                    destination: AppleTalkAddress(network: egress.address.network, node: 0xFF, socket: NBPConstants.nisSocket),
                    protocolType: DDPConstants.protocolNBP,
                    payload: payload,
                    hopCount: 1
                )
                await transmit(p1LkUpDDP, outPort: portID, target: .phase1Broadcast)
            }
        }
    }
}
