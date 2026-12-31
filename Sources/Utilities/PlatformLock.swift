// PlatformLock.swift
// Utilities

#if !os(WASI)
import Foundation
#endif

/// The one lock for code that is also built for the browser.
///
/// The browser build (WASI) has no threads, so there it only runs the body. Everywhere else it is
/// an `NSLock`, so the body must not take the same lock again. Code that is never built for the
/// browser should use `Synchronization.Mutex`, which also holds the value it guards.
public final class PlatformLock: @unchecked Sendable {
    #if !os(WASI)
    private let lock = NSLock()
    #endif

    public init() {}

    /// Runs `body` while holding the lock.
    public func withLock<T>(_ body: () throws -> T) rethrows -> T {
        #if !os(WASI)
        lock.lock()
        defer { lock.unlock() }
        #endif
        return try body()
    }
}
