// AppleTalkServerLink.swift
// AppleTalkCore
//
// Where a server with one listening socket gets that socket from, so that the server itself need not
// know whether it runs on a node of its own, on one that it shares, or on a socket it was handed.
//
// - Inside AppleTalk, Second Edition (1990), Chapter 4: Datagram Delivery Protocol (sockets, p. 4-5)

/// The connection of one AppleTalk server to the network.
public enum AppleTalkServerLink: Sendable {
    /// A node that others use too. Whoever started it stops it.
    case shared(any AppleTalkSocketSource)
    /// A socket that is bound already.
    case bound(any AppleTalkServerSocket)
    /// A transport for this server alone.
    case own(AppleTalkSocketHost)

    /// - Parameters:
    ///   - io: The transport, or a bound socket.
    ///   - interface: What `io.open` is given.
    ///   - address: Use this address instead of acquiring one.
    ///   - ownsIO: Open and close the transport. Otherwise it is open already and stays open.
    public init(
        io: any AppleTalkDatagramIO, interface: String, address: AppleTalkAddress? = nil, ownsIO: Bool = true
    ) {
        if let socket = io as? any AppleTalkServerSocket {
            self = .bound(socket)
        } else {
            self = .own(AppleTalkSocketHost(
                io: io, interface: interface, options: .init(ownsTransport: ownsIO, address: address)
            ))
        }
    }

    /// The node that gives out sockets, if it is known.
    var source: (any AppleTalkSocketSource)? {
        switch self {
        case .shared(let source): source
        case .own(let host): host
        case .bound: nil
        }
    }

    /// Starts what this server owns and binds its socket. `number` is ignored for a bound socket.
    ///
    /// `close(_:)` during this call ends it with an error. The caller then has nothing to clean up.
    public func open(socket number: UInt8?) async throws -> any AppleTalkServerSocket {
        switch self {
        case .shared(let source):
            return try await source.bindSocket(number)
        case .bound(let socket):
            return socket
        case .own(let host):
            try await host.start()
            do {
                return try host.openSocket(number)
            } catch AppleTalkNodeError.closed {
                // Closed meanwhile. It may even have been started again, so leave it alone.
                throw CancellationError()
            } catch {
                await host.stop()
                throw error
            }
        }
    }

    /// Closes the server's socket with its names, and stops what this server owns. Without a socket it
    /// ends an `open(socket:)` that is still going on.
    public func close(_ socket: (any AppleTalkServerSocket)?) async {
        await socket?.close()
        if case .own(let host) = self { await host.stop() }
    }
}
