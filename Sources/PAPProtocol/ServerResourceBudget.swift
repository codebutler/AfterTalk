// ServerResourceBudget.swift
// PAPProtocol
//
// Connection and memory limits shared by the TCP print servers (`LPRServer`, RFC 1179, and
// the AirPrint IPP server, RFC 8010 / RFC 8011). Neither protocol authenticates its clients
// or limits what they may send, so the servers have to.

#if !os(WASI)

import Foundation

/// Connection count and buffered bytes shared by all connections of one running print server.
public final class ServerResourceBudget: @unchecked Sendable {
    private let lock = NSLock()
    private let maxConnections: Int
    private let maxBytes: Int
    private var connections = 0
    private var bytes = 0

    /// Create an unused budget.
    public init(maxConnections: Int, maxBytes: Int) {
        self.maxConnections = maxConnections
        self.maxBytes = maxBytes
    }

    /// Reserve one connection slot. Returns `false` when all are in use.
    public func openConnection() -> Bool {
        lock.withLock {
            guard connections < maxConnections else { return false }
            connections += 1
            return true
        }
    }

    /// Return a slot reserved by ``openConnection()``.
    public func closeConnection() {
        lock.withLock { connections -= 1 }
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
