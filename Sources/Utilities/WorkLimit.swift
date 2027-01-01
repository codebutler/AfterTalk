// WorkLimit.swift
// Utilities

/// Ends long work on data from others that is out of proportion, such as a web page made to keep the converter busy.
///
/// The work runs inside ``run(_:)`` and its loops call ``check()``, so the functions in between need no extra
/// parameter. Outside of it `check()` does nothing.
public final class WorkLimit: @unchecked Sendable {
    public struct Stopped: Error, CustomStringConvertible {
        public var description: String { "The work took too long." }
    }

    @TaskLocal private static var current: WorkLimit?

    private let duration: Duration
    private let lock = PlatformLock()
    private var end: ContinuousClock.Instant?
    private var isCancelled = false
    private var wasStopped = false

    public init(_ duration: Duration) {
        self.duration = duration
    }

    /// Lets the next check end the work, because nobody needs the result any more.
    public func cancel() {
        lock.withLock { isCancelled = true }
    }

    /// Runs `body`, and throws ``Stopped`` if a check ended it, even when code in between caught the error.
    public func run<T>(_ body: () throws -> T) throws -> T {
        lock.withLock { end = .now + duration }
        return try Self.$current.withValue(self) {
            try Self.check()
            let result = Result { try body() }
            if lock.withLock({ wasStopped }) { throw Stopped() }
            return try result.get()
        }
    }

    /// Throws ``Stopped`` when the time is up or the work was cancelled.
    public static func check() throws {
        if isOver { throw Stopped() }
    }

    /// For loops in functions that don't throw. They return early with anything, because ``run(_:)`` throws then.
    public static var isOver: Bool {
        guard let current else { return false }
        let now = ContinuousClock.now
        return current.lock.withLock {
            if current.isCancelled || current.end.map({ now >= $0 }) == true { current.wasStopped = true }
            return current.wasStopped
        }
    }
}
