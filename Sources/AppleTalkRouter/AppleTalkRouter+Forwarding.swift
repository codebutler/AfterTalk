// AppleTalkRouter+Forwarding.swift
// AppleTalkRouter

import Foundation
import Logging
import AppleTalkCore

/// Passes datagrams from port to port and hands those for the router itself to its sockets (*Inside AppleTalk, 2nd Ed.*, Ch. 4 and Ch. 5, Fig. 5-7).
extension AppleTalkRouter {
    // MARK: - DDP Forwarder (Inside AppleTalk Ch. 4 & Ch. 5 Fig. 5-7)

    func handleIncomingPacket(_ packet: IncomingRouterPacket) async {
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
    func isDirectlyConnectedLocalRoute(_ entry: RouteEntry) -> Bool {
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
    static func nbpRequestorNetwork(in datagram: DDPDatagram) -> UInt16? {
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
    func isCrossPortFlowAllowed(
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

    func transmit(_ datagram: DDPDatagram, outPort portID: String, target: RouterPortDeliveryTarget) async {
        guard let port = activePorts[portID]?.port else { return }
        do {
            try await port.sendDDP(datagram, target: target)
            // Mutate in-place after `await` so concurrent counter/policy updates are preserved.
            activePorts[portID]?.txPackets += 1
        } catch {
            routerLogger.debug("TX failed on port '\(portID)': \(error.localizedDescription)")
        }
    }

    func recordDrop(on portID: String) {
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

    func sendReply(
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

        var requests = requestBurst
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

    func takeRequest(from portID: String) -> Bool {
        withAllowance(of: portID, unlimited: true) { $0.takeRequest() }
    }

    func takeBytes(_ count: Int, forAnswersTo portID: String) -> Bool {
        withAllowance(of: portID, unlimited: true) { $0.takeBytes(count) }
    }

    func bytesLeft(forAnswersTo portID: String) -> Int {
        withAllowance(of: portID, unlimited: .max) { $0.bytesLeft }
    }
}
