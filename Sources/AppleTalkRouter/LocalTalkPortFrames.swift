// LocalTalkPortFrames.swift
// AppleTalkRouter
//
// How a router port on a LocalTalk link packs and unpacks DDP packets, over LToUDP and TashTalk alike.

import AppleTalkCore

extension LLAPFrame {
    /// Pack a packet that a router port sends from `node`.
    ///
    /// It always gets the long header, which keeps the network numbers and the hop count
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-19). LocalTalk has no multicast, so what is meant for a
    /// zone goes to all stations.
    static func routed(_ datagram: DDPDatagram, to target: RouterPortDeliveryTarget, from node: UInt8) -> LLAPFrame {
        let destinationNode: UInt8
        switch target {
        case .broadcast, .phase1Broadcast, .zoneMulticast:
            destinationNode = 0xFF
        case .directLink(let bytes):
            destinationNode = bytes.first ?? 0xFF
        case .phase1DirectLink(_, let node):
            destinationNode = node
        case .unicast(let nextHop):
            destinationNode = nextHop.node == 0 ? 0xFF : nextHop.node
        }
        return LLAPFrame(
            destinationNode: destinationNode,
            sourceNode: node,
            lapType: LToUDPConstants.lapDDPLong,
            payload: DDPHelper.buildLongHeader(
                destination: datagram.destination,
                source: datagram.source,
                protocolType: datagram.protocolType,
                payload: datagram.payload,
                hopCount: datagram.hopCount,
                checksum: datagram.checksum
            )
        )
    }

    /// Unpack a data frame heard by the router port `portID`. Returns `nil` if it is not for the port;
    /// the traffic between two other stations is noted for the Network Map.
    ///
    /// - Parameters:
    ///   - address: The port's address. Nothing is accepted before it has a node ID.
    ///   - interface: Name of the link in `AppleTalkInterfaceTrafficRegistry`.
    ///   - isClaimed: Whether a node ID is the port's besides that of `address`.
    func incomingPacket(
        portID: String,
        address: AppleTalkAddress,
        interface: String?,
        isClaimed: (UInt8) -> Bool = { _ in false }
    ) -> IncomingRouterPacket? {
        guard address.node != 0,
              lapType == LToUDPConstants.lapDDPShort || lapType == LToUDPConstants.lapDDPLong else {
            return nil
        }
        guard destinationNode == address.node || destinationNode == 0xFF || isClaimed(destinationNode) else {
            // A frame between two others, which the port hears but does not forward
            // (*Inside AppleTalk, 2nd Ed.*, Ch. 1 p. 1-5, Ch. 4 pp. 4-6–4-8).
            if let interface {
                LLAPTrafficObserver.recordThirdPartyFlow(
                    lapType: lapType, destination: destinationNode, source: sourceNode,
                    payload: payload, network: address.network, node: address.node, interface: interface
                )
            }
            return nil
        }
        guard let datagram = toDDPDatagram(localNetwork: address.network) else { return nil }
        return IncomingRouterPacket(
            portID: portID,
            datagram: datagram,
            sourceLinkAddress: [sourceNode],
            wasBroadcastOrMulticast: destinationNode == 0xFF
        )
    }
}
