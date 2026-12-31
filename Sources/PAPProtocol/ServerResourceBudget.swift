// ServerResourceBudget.swift
// PAPProtocol
//
// Connection and memory limits shared by the TCP print servers (`LPRServer`, RFC 1179, and
// the AirPrint IPP server, RFC 8010 / RFC 8011). Neither protocol authenticates its clients
// or limits what they may send, so the servers have to.

#if !os(WASI)

import Foundation

/// Connection count and buffered bytes shared by all connections of one running print server.
/// One client address gets at most half of the connections, so it cannot shut out all others.
public final class ServerResourceBudget: @unchecked Sendable {
    private let lock = NSLock()
    private let maxConnections: Int
    private let maxBytes: Int
    private var connections: [String: Int] = [:]
    private var bytes = 0

    /// Create an unused budget.
    public init(maxConnections: Int, maxBytes: Int) {
        self.maxConnections = maxConnections
        self.maxBytes = maxBytes
    }

    /// Reserve one connection slot for the client at `peer`. Returns `false` when all slots, or all
    /// that this client may have, are in use.
    public func openConnection(from peer: String) -> Bool {
        lock.withLock {
            guard connections.values.reduce(0, +) < maxConnections,
                  connections[peer, default: 0] < max(1, maxConnections / 2) else { return false }
            connections[peer, default: 0] += 1
            return true
        }
    }

    /// Return a slot reserved by ``openConnection(from:)``.
    public func closeConnection(from peer: String) {
        lock.withLock {
            let remaining = connections[peer, default: 0] - 1
            connections[peer] = remaining > 0 ? remaining : nil
        }
    }

    /// Reserve `count` buffered bytes. Returns `false` when the total would exceed the limit.
    public func reserve(_ count: Int) -> Bool {
        lock.withLock {
            guard bytes + count <= maxBytes else { return false }
            bytes += count
            return true
        }
    }

    /// Return bytes reserved by ``reserve(_:)``.
    public func release(_ count: Int) {
        lock.withLock { bytes -= count }
    }
}

#endif // !os(WASI)
