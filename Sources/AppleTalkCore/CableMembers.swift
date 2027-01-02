// CableMembers.swift
// AppleTalkCore
//
// References:
// - Inside AppleTalk, Second Edition (1990), Chapter 4: Datagram Delivery Protocol (network numbers and
//   the startup range, pp. 4-7 to 4-9)
// - Inside AppleTalk, Second Edition (1990), Chapter 5: Routing Table Maintenance Protocol (RTMP Data, pp. 5-14
//   to 5-20)
// - Inside AppleTalk, Second Edition (1990), Chapter 8: Zone Information Protocol (GetNetInfo, p. 8-9)

import Utilities

/// Tells the Macs on the same cable as a server from those behind a router, which can be anywhere: with a
/// peer, or on a worldwide network.
public final class CableMembers: Sendable {
    private let socket: any AppleTalkServerSocket
    private let link: AppleTalkServerLink

    private struct State {
        var range: AppleTalkNetworkRange?
        var askedAt: ContinuousClock.Instant?
    }

    private let state = Locked(State())

    public init(of socket: any AppleTalkServerSocket, link: AppleTalkServerLink) {
        self.socket = socket
        self.link = link
    }

    /// Whether a node with this network number is on the cable.
    ///
    /// An extended cable can have several numbers, which only its router knows. The router is asked the first
    /// time that an unknown number turns up, so a Mac may have to repeat its first question. Macs do that.
    public func contains(_ network: UInt16) -> Bool {
        // Zero means "this network". Numbers of the startup range are never routed (Ch. 4 p. 4-8).
        if network == 0 || network == socket.boundAddress.network || (0xFF00...0xFFFE).contains(network) { return true }
        let (isKnown, asks) = state.withLock { state in
            if let range = state.range, range.contains(network), range.contains(socket.boundAddress.network) {
                return (true, false)
            }
            if let askedAt = state.askedAt, ContinuousClock.now - askedAt < .seconds(30) { return (false, false) }
            state.askedAt = .now
            return (false, true)
        }
        if asks { Task { await askRouter() } }
        return isKnown
    }

    /// Whether a node with this network number is on the cable, or on one that a router joins to it directly.
    /// Networks behind a tunnel or with a peer are always further away.
    public func containsOrIsNext(to network: UInt16) -> Bool {
        contains(network) || link.source?.isNextCable(network) == true
    }

    private func askRouter() async {
        // With a socket of its own, because the server reads from the other one.
        guard let source = link.source,
              let socket = try? await source.bindSocket(nil) else { return }
        let router = await AppleTalkZoneDiscovery.probeRouter(io: socket, replySocket: socket.boundAddress.socket)
        await socket.close()
        if let router { state.withLock { $0.range = router.networkRange } }
    }
}

/// The cables that the routers of this cable are connected to themselves.
///
/// A router says every 10 seconds how far away each network is, and 0 is a cable of its own. A network that it
/// reaches through a tunnel (RFC 1504) or another router is at least 1 away. So this tells local cables from the
/// rest of the world, whoever made the router.
struct NeighborCables: Sendable {
    private static let lifetime = AppleTalkNode.routerLifetime
    private static let limit = 256
    private var heardAt: [AppleTalkNetworkRange: ContinuousClock.Instant] = [:]

    /// Looks at RTMP Data that arrived. Other datagrams are ignored.
    mutating func note(_ datagram: AppleTalkDatagram, now: ContinuousClock.Instant = .now) {
        guard datagram.protocolType == RTMPConstants.dataProtocolType, datagram.destinationNode == 0xFF,
              let packet = RTMPParser.parseDataPacket(datagram.payload),
              // Routers send it on their own cable only, and never pass it on.
              datagram.sourceNode == packet.header.routerNode,
              datagram.sourceNet == 0 || packet.header.networkRange.contains(datagram.sourceNet) else { return }
        heardAt = heardAt.filter { now - $0.value < Self.lifetime }
        // A cable that one router is connected to can be further away for another, so a longer distance says nothing.
        for tuple in packet.tuples where tuple.distance == 0 {
            if heardAt.count < Self.limit || heardAt[tuple.networkRange] != nil {
                heardAt[tuple.networkRange] = now
            }
        }
    }

    func contains(_ network: UInt16, now: ContinuousClock.Instant = .now) -> Bool {
        heardAt.contains { $0.key.contains(network) && now - $0.value < Self.lifetime }
    }
}
