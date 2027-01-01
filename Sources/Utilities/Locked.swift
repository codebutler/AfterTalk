// Locked.swift
// Utilities

#if !os(WASI)
import Synchronization
#endif

/// A value that can only be reached while holding its lock.
///
/// Use it instead of a separate lock beside a variable: the compiler then checks that nothing touches
/// the value without the lock, and the type that owns it needs no `@unchecked Sendable`. Unlike a
/// `Mutex` it can be shared and captured, and it is also built for the browser, which has no threads.
///
/// The lock is not recursive, so `body` must not use the same `Locked` again. Keep it short, and don't
/// call out to code that you don't know from inside it.
#if os(WASI)
public final class Locked<Value>: @unchecked Sendable {
    private var value: Value

    public init(_ value: sending Value) {
        self.value = value
    }

    /// Runs `body` with the value.
    public func withLock<Result, Failure: Error>(
        _ body: (inout Value) throws(Failure) -> Result
    ) throws(Failure) -> Result {
        try body(&value)
    }
}
#else
public final class Locked<Value>: Sendable {
    private let value: Mutex<Value>

    public init(_ value: sending Value) {
        self.value = Mutex(value)
    }

    /// Runs `body` with the value while holding the lock.
    public func withLock<Result, Failure: Error>(
        _ body: (inout sending Value) throws(Failure) -> sending Result
    ) throws(Failure) -> sending Result {
        try value.withLock(body)
    }
}
#endif
