// PeerServiceGate.swift
// AppleTalkP2P
//
// Which AppleShare and printing traffic a peer may send, decided from what the services answered.

import AppleTalkCore
import AppleTalkRouter
import Foundation
import Utilities

/// Keeps a peer to the services it may use here (`docs/P2P_PROTOCOL.md` §7.3, Invariant 3).
///
/// ASP and PAP both run on ATP, on any socket, and one packet does not always tell which it is: ASP puts
/// its function in the first ATP user byte and the session ID in the second (*Inside AppleTalk, 2nd Ed.*,
/// Ch. 11), PAP a connection ID in the first and its function in the second (Ch. 10 pp. 10-10–10-14). So this
/// watches the packets that leave for the peer. NBP answers and the answers to `OpenSess` and `OpenConn` say
/// what a socket is. A request that could open a service the peer may not use is refused, unless its
/// socket is known to be something else.
///
/// All addresses are those on this side, before network numbers are remapped for the peer.
public final class PeerServiceGate: Sendable {
    private let sockets = Locked(KnownSockets())

    public init() {}

    /// Whether `datagram`, which came from the peer, may go on to the services and networks here.
    func accepts(_ datagram: DDPDatagram, policy: PortForwardingPolicy) -> Bool {
        sockets.withLock { $0.accepts(datagram, policy: policy) }
    }

    /// Learns from a datagram that leaves for the peer.
    func willSend(_ datagram: DDPDatagram) {
        sockets.withLock { $0.willSend(datagram) }
    }
}

/// What a ``PeerServiceGate`` has learned about the sockets on this side.
private struct KnownSockets {
    /// What a socket on this side is.
    private enum Role {
        /// A file server's listening or session socket.
        case fileServer
        /// The socket of a program here that is logged in to a file server of the peer.
        case fileClient
        /// A printer, or its socket for one connection.
        case printer
        /// The socket of a program here that prints on a printer of the peer.
        case printClient
    }

    /// What a peer may start with a service here: a session (ASP) or a connection to a printer (PAP).
    private enum Contact { case openSession, openConnection }

    /// An ATP transaction that the peer started: the server's address, its own node and socket, and the ID.
    private struct Transaction: Equatable {
        let server: AppleTalkAddress
        let node: UInt8
        let socket: UInt8
        let id: UInt16
    }

    /// The parts of an ATP packet used here (Ch. 9 Fig. 9-3): control byte, transaction ID, four user bytes
    /// and the first bytes of data.
    private struct ATP {
        static let request: UInt8 = 0x40, response: UInt8 = 0x80
        let function: UInt8
        let id: UInt16
        let user: [UInt8]
        let data: [UInt8]

        init?(_ datagram: DDPDatagram) {
            guard datagram.protocolType == DDPConstants.protocolATP, datagram.payload.count >= 8 else { return nil }
            let bytes = [UInt8](datagram.payload.prefix(12))
            function = bytes[0] & 0xC0
            id = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
            user = Array(bytes[4..<8])
            data = Array(bytes[8...])
        }
    }

    private static let maxSockets = 2048
    private static let maxContacts = 256

    private var roles: [AppleTalkAddress: Role] = [:]
    /// The addresses in `roles`, oldest first.
    private var order: [AppleTalkAddress] = []
    private var contacts: [(transaction: Transaction, kind: Contact)] = []

    mutating func accepts(_ datagram: DDPDatagram, policy: PortForwardingPolicy) -> Bool {
        let role = roles[datagram.destination]
        // This also ends what is still open when the permission is taken away.
        if role == .printer, !policy.allowPrinting { return false }
        if role == .fileServer, !policy.allowAppleShare { return false }
        guard let atp = ATP(datagram), atp.function == ATP.request else { return true }

        // PAP OpenConn (1) and SendStatus (8). In ASP the same byte is the session ID.
        let mayBePAPContact = atp.user[1] == 1 || atp.user[1] == 8
        if mayBePAPContact, !policy.allowPrinting, role == nil { return false }
        // ASP GetStatus (3) and OpenSess (4, with protocol version 0x0100). In PAP the same byte is the
        // connection ID, and bytes 3 and 4 of OpenConn are 0. An OpenSess of that shape names version 0,
        // which the ASP server refuses with aspBadVersNum (Ch. 11 p. 11-27).
        if atp.user[0] == 3 || atp.user[0] == 4, !policy.allowAppleShare, role == nil {
            guard atp.user[1] == 1, atp.user[2] == 0, atp.user[3] == 0 else { return false }
        }

        if atp.user[0] == 4, atp.user[1] > 8 {
            expect(.openSession, datagram, atp)
        } else if atp.user[1] == 1, role != .fileServer {
            expect(.openConnection, datagram, atp)
        }
        return true
    }

    mutating func willSend(_ datagram: DDPDatagram) {
        if datagram.protocolType == DDPConstants.protocolNBP {
            guard datagram.payload.first.map({ $0 >> 4 }) == NBPConstants.lookupReply else { return }
            let tuples = NBPParser.parseLookupReply(datagram.payload)
            for tuple in tuples {
                let address = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                if P2PPacketPolicyFilter.isClassicPrinterNBPEntityType(tuple.type) {
                    learn(.printer, at: address)
                } else if P2PPacketPolicyFilter.isFileServerNBPEntityType(tuple.type) {
                    learn(.fileServer, at: address)
                } else {
                    // The address belongs to something else now.
                    forget(address)
                }
            }
            return
        }
        guard let atp = ATP(datagram) else { return }
        func here(_ socket: UInt8) -> AppleTalkAddress {
            AppleTalkAddress(network: datagram.source.network, node: datagram.source.node, socket: socket)
        }
        switch atp.function {
        case ATP.request:
            // A program here opens a session or connection at the peer, and names its own socket.
            if atp.user[0] == 4, atp.user[1] >= 0x80, atp.user[2] == 1, atp.user[3] == 0 {
                learn(.fileClient, at: here(atp.user[1]))
            } else if atp.user[1] == 1, atp.user[2] == 0, atp.user[3] == 0, let socket = atp.data.first, socket >= 0x80 {
                learn(.printClient, at: here(socket))
            }
        case ATP.response:
            let transaction = Transaction(
                server: datagram.source, node: datagram.destination.node, socket: datagram.destination.socket, id: atp.id
            )
            guard let index = contacts.firstIndex(where: { $0.transaction == transaction }) else { return }
            switch contacts[index].kind {
            case .openSession:
                // OpenSessReply: the session socket, the session ID, and an error code (Ch. 11 Fig. 11-10).
                guard atp.user[2] == 0, atp.user[3] == 0 else { break }
                learn(.fileServer, at: here(atp.user[0]))
            case .openConnection:
                // OpenConnReply (2): the printer's socket, a flow quantum and a result (Ch. 10 Fig. 10-4).
                if atp.user[1] == 2, atp.data.count == 4, atp.data[2] == 0, atp.data[3] == 0 {
                    learn(.printer, at: here(atp.data[0]))
                } else if atp.data.isEmpty, atp.user[0] != 0, atp.user[1] != 0, atp.user[2] == 0, atp.user[3] == 0 {
                    // No PAP reply has an empty body, but an OpenSessReply that opened a session does
                    // (Ch. 11 Fig. 11-10): the request was an ASP OpenSess, and the socket a file server's.
                    learn(.fileServer, at: here(atp.user[0]))
                }
            }
            contacts.remove(at: index)
        default:
            break
        }
    }

    private mutating func expect(_ kind: Contact, _ datagram: DDPDatagram, _ atp: ATP) {
        let transaction = Transaction(
            server: datagram.destination, node: datagram.source.node, socket: datagram.source.socket, id: atp.id
        )
        contacts.removeAll { $0.transaction == transaction }
        if contacts.count >= Self.maxContacts { contacts.removeFirst() }
        contacts.append((transaction, kind))
    }

    private mutating func learn(_ role: Role, at address: AppleTalkAddress) {
        guard roles.updateValue(role, forKey: address) == nil else { return }
        order.append(address)
        if order.count > Self.maxSockets { roles.removeValue(forKey: order.removeFirst()) }
    }

    private mutating func forget(_ address: AppleTalkAddress) {
        guard roles.removeValue(forKey: address) != nil else { return }
        order.removeAll { $0 == address }
    }
}

/// The ``PeerServiceGate`` of each peer. Kept while a trusted peer reconnects, because its sessions with
/// servers on this side can outlive the link.
final class PeerServiceGates: Sendable {
    private let gates = Locked([String: PeerServiceGate]())

    func gate(forPeer peerID: String) -> PeerServiceGate {
        gates.withLock { gates in
            let key = peerID.lowercased()
            if let gate = gates[key] { return gate }
            let gate = PeerServiceGate()
            gates[key] = gate
            return gate
        }
    }

    func remove(peerID: String) {
        gates.withLock { $0[peerID.lowercased()] = nil }
    }
}
