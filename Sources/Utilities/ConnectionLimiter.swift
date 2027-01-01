// ConnectionLimiter.swift
// Utilities

#if !os(WASI)
import Foundation

/// Counts the client connections of a server up to a limit.
public final class ConnectionLimiter: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var count = 0

    public init(limit: Int) {
        self.limit = limit
    }

    /// Takes a place. Every `true` needs one ``release()``.
    public func acquire() -> Bool {
        lock.withLock {
            guard count < limit else { return false }
            count += 1
            return true
        }
    }

    public func release() {
        lock.withLock { count -= 1 }
    }
}
#endif
