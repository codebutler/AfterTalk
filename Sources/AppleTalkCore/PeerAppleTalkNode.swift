// PeerAppleTalkNode.swift
// AppleTalkCore
//
// The interface name that stands for the links to peers. Code that opens an AppleTalk interface by its
// name, such as "en0", reaches the services of connected peers with the name "p2p".
//
// - docs/P2P_PROTOCOL.md §7.2 (standalone peers)
// - Inside AppleTalk, Second Edition (1990), Chapter 4: Datagram Delivery Protocol

import Utilities

/// This program's AppleTalk node on the links to peers.
///
/// Unlike a network interface, the links can't be opened a second time: they have one address, which
/// follows from the peer key, and one reader. So everything that uses them takes a socket (*Inside
/// AppleTalk, 2nd Ed.*, Ch. 4 p. 4-5) of the one ``AppleTalkSocketHost`` that Peer Sharing runs.
public enum PeerAppleTalkNode {
    /// The name of the links where an interface name is expected.
    public static let interface = "p2p"

    /// The running node. Whoever starts Peer Sharing sets it, and clears it at the end.
    public static let slot = AppleTalkHostSlot()

    public static var host: AppleTalkSocketHost? {
        get { slot.host }
        set { slot.host = newValue }
    }

    /// Whether `name` is ``interface``, or the name of one peer.
    public static func isPeerInterface(_ name: String) -> Bool {
        name.lowercased() == interface || peerID(inInterface: name) != nil
    }

    /// The name that reaches only this peer. An AppleTalk address alone does not say whose it is: another
    /// peer can have it later. So everything that keeps an address, or signs in to one, uses this name.
    public static func interface(ofPeer peerID: String) -> String { "\(interface):\(peerID.lowercased())" }

    /// The peer in an ``interface(ofPeer:)``, or `nil` for any other name.
    public static func peerID(inInterface name: String) -> String? {
        let prefix = interface + ":"
        guard name.lowercased().hasPrefix(prefix), name.count > prefix.count else { return nil }
        return name.dropFirst(prefix.count).lowercased()
    }

    private nonisolated(unsafe) static var currentOwner: (@Sendable (AppleTalkAddress) -> String?)?

    /// Says which peer has an address now. Set together with ``host``.
    public static var owner: (@Sendable (AppleTalkAddress) -> String?)? {
        get { ownerLock.withLock { unsafe currentOwner } }
        set { ownerLock.withLock { unsafe currentOwner = newValue } }
    }
    private static let ownerLock = PlatformLock()

    /// Opens a socket with the number `preferred`, or a free one when that is in use or not given. The
    /// caller closes it.
    ///
    /// The number is always a dynamic one (128 to 254, *Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-6), whatever
    /// is preferred. By that the links tell a client from a server: only a dynamic socket gets the answers
    /// of a peer that may use nothing here (`docs/P2P_PROTOCOL.md` §7.2).
    ///
    /// With an ``interface(ofPeer:)``, the socket sends only to that peer. This is checked for each
    /// datagram, so a password never goes to another peer that got the address meanwhile.
    public static func openSocket(
        preferring preferred: UInt8? = nil, interface name: String = interface
    ) throws -> AppleTalkHostSocket {
        let socket = try openSocket(preferring: preferred)
        if let peer = peerID(inInterface: name) {
            socket.setDestinationCheck { address in
                guard owner?(address) == peer else { throw PeerAppleTalkError.notConnected }
            }
        }
        return socket
    }

    private static func openSocket(preferring preferred: UInt8?) throws -> AppleTalkHostSocket {
        guard let host else { throw PeerAppleTalkError.notRunning }
        let preferred = preferred.flatMap { AppleTalkNode.dynamicSockets.contains($0) ? $0 : nil }
        do {
            return try host.openSocket(preferred)
        } catch AppleTalkNodeError.socketInUse {
            return try host.openSocket()
        } catch AppleTalkNodeError.closed {
            throw PeerAppleTalkError.notRunning
        }
    }
}

/// A place for an AppleTalk node that comes and goes, and for the servers that follow it.
///
/// They start whenever there is a node, whether that comes before or after them.
public final class AppleTalkHostSlot: Sendable {
    private let lock = PlatformLock()
    private nonisolated(unsafe) var current: AppleTalkSocketHost?
    private nonisolated(unsafe) var observers: [Int: AsyncStream<AppleTalkSocketHost?>.Continuation] = [:]
    private nonisolated(unsafe) var lastObserver = 0

    public init() {}

    public var host: AppleTalkSocketHost? {
        get { lock.withLock { unsafe current } }
        set {
            lock.withLock {
                guard unsafe current !== newValue else { return }
                unsafe current = newValue
                for observer in unsafe observers.values { observer.yield(newValue) }
            }
        }
    }

    /// The node, or `nil`, now and after each change. A reader that is behind gets only the latest.
    public func hosts() -> AsyncStream<AppleTalkSocketHost?> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: AppleTalkSocketHost?.self, bufferingPolicy: .bufferingNewest(1)
        )
        let id = lock.withLock {
            unsafe lastObserver += 1
            unsafe observers[lastObserver] = continuation
            continuation.yield(unsafe current)
            return unsafe lastObserver
        }
        continuation.onTermination = { [weak self] _ in self?.removeObserver(id) }
        return stream
    }

    private func removeObserver(_ id: Int) {
        lock.withLock { unsafe observers[id] = nil }
    }
}

/// Why the peers can't be reached.
public enum PeerAppleTalkError: Error, Equatable, CustomStringConvertible {
    case notRunning
    case notConnected

    public var description: String {
        switch self {
        case .notRunning: "Peer Sharing is off. Start it in Settings, Peers."
        case .notConnected: "The peer is not connected. See Settings, Peers."
        }
    }
}
