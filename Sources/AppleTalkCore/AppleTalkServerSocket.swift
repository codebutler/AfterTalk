// AppleTalkServerSocket.swift
// AppleTalkCore
//
// What an AppleTalk server is written against: a source of DDP sockets, and the sockets it gives out.
// On raw Ethernet the source is an `AppleTalkNode`, on any other transport an `AppleTalkSocketHost`.
//
// - Inside AppleTalk, Second Edition (1990), Chapter 4: Datagram Delivery Protocol (sockets, p. 4-5)
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (names table, p. 7-5)

/// A bound socket that a server listens on. It knows its address, registers names on it and answers a
/// request directly at the hardware address that the request came from.
public protocol AppleTalkServerSocket: AppleTalkBoundSocketIO, AppleTalkNameRegistering, AppleTalkDirectReplying {
    /// Registers exactly these names on this socket and removes its others. If one is refused, nothing
    /// changes.
    func replaceNBPNames(_ names: [NBPName]) throws
    /// Lets `source` answer lookups besides the registered names, for a server whose names depend on
    /// the question. A MacIP gateway, for example, answers for every address outside its subnet.
    func answerNBPLookups(with source: NBPNameSource?) throws
}

/// Gives out the sockets of one AppleTalk node, which owns the address, the link and the names table.
public protocol AppleTalkSocketSource: Sendable {
    /// Binds `number`, or the next free dynamic socket (128 to 254) when `nil`.
    func bindSocket(_ number: UInt8?) async throws -> any AppleTalkServerSocket
    /// Whether only one socket can be bound at a time, because the transport has just one. Its number
    /// may then differ from the one asked for.
    var hasSingleSocket: Bool { get }
    /// Whether `network` is a cable that a router joins directly to the one of this node (``NeighborCables``).
    func isNextCable(_ network: UInt16) -> Bool
}

extension AppleTalkSocketSource {
    public func isNextCable(_ network: UInt16) -> Bool { false }
}

extension AppleTalkNode: AppleTalkSocketSource {
    public func bindSocket(_ number: UInt8?) async throws -> any AppleTalkServerSocket {
        try await openSocket(number)
    }

    public var hasSingleSocket: Bool { false }
}

/// Hands out DDP's dynamically assigned socket numbers in turn, so that a released number is not used
/// again at once. Late datagrams for an old session then go nowhere.
struct DynamicSocketNumbers: Sendable {
    private var next = AppleTalkNode.dynamicSockets.lowerBound

    /// The next number that `isFree`, or `nil` if there is none.
    mutating func take(where isFree: (UInt8) -> Bool) -> UInt8? {
        let range = AppleTalkNode.dynamicSockets
        for _ in range {
            let candidate = next
            next = candidate == range.upperBound ? range.lowerBound : candidate + 1
            if isFree(candidate) { return candidate }
        }
        return nil
    }
}
