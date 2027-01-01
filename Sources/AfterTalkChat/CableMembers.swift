// CableMembers.swift
// AfterTalkChat
//
// References:
// - Inside AppleTalk, Second Edition (1990), Chapter 4: Datagram Delivery Protocol (network numbers and
//   the startup range, pp. 4-7 to 4-9)
// - Inside AppleTalk, Second Edition (1990), Chapter 8: Zone Information Protocol (GetNetInfo, p. 8-9)

import AppleTalkCore
import Utilities

/// Tells the Macs on the same cable as a server from those behind a router, which can be anywhere: with a
/// peer, or on a worldwide network.
final class CableMembers: @unchecked Sendable {
    private let socket: any AppleTalkServerSocket
    private let link: AppleTalkServerLink
    private let lock = PlatformLock()
    private var range: AppleTalkNetworkRange?
    private var askedAt: ContinuousClock.Instant?

    init(of socket: any AppleTalkServerSocket, link: AppleTalkServerLink) {
        self.socket = socket
        self.link = link
    }

    /// Whether a node with this network number is on the cable.
    ///
    /// An extended cable can have several numbers, which only its router knows. The router is asked the first
    /// time that an unknown number turns up, so a Mac may have to repeat its first question. Macs do that.
    func contains(_ network: UInt16) -> Bool {
        // Zero means "this network". Numbers of the startup range are never routed (Ch. 4 p. 4-8).
        if network == 0 || network == socket.boundAddress.network || (0xFF00...0xFFFE).contains(network) { return true }
        let (isKnown, asks) = lock.withLock {
            if let range, range.contains(network) { return (true, false) }
            if let askedAt, ContinuousClock.now - askedAt < .seconds(30) { return (false, false) }
            askedAt = .now
            return (false, true)
        }
        if asks { Task { await askRouter() } }
        return isKnown
    }

    private func askRouter() async {
        // With a socket of its own, because the server reads from the other one.
        guard case .shared(let source) = link,
              let socket = try? await source.bindSocket(nil) else { return }
        let router = await AppleTalkZoneDiscovery.probeRouter(io: socket, replySocket: socket.boundAddress.socket)
        await socket.close()
        if let router { lock.withLock { range = router.networkRange } }
    }
}

extension AppleTalkServerSocket {
    /// Registers all the names of this socket, which only Macs on the same cable find.
    func registerNBPNames(_ names: [NBPName], for members: CableMembers) throws {
        // Each name of a socket has a number of its own (*Inside AppleTalk*, 2nd Ed., Ch. 7 p. 7-6).
        let names = names.enumerated().map { number, name in
            NBPRegisteredName(
                object: name.object, type: name.type, zone: name.zone, socket: boundAddress.socket,
                enumerator: UInt8(clamping: number), isForCableOnly: true
            )
        }
        try answerNBPLookups { request in
            let found = names.filter { $0.matches(object: request.object, type: request.type) }
            return !found.isEmpty && members.contains(request.network) ? found : []
        }
    }
}
