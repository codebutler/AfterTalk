// ManualSleep.swift
// TestSupport

import Foundation

/// A sleep that ends when the test says so, for code that takes its sleep function as a parameter.
/// It replaces real waits, which make a test slow and let it fail on a busy machine.
public final class ManualSleep: @unchecked Sendable {
    private struct Sleeper {
        let id: UInt64
        let duration: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var sleepers: [Sleeper] = []
    private var nextID: UInt64 = 0
    private var cancelled: Set<UInt64> = []

    public init() {}

    /// Pass this in place of `Task.sleep(for:)`.
    @Sendable public func sleep(_ duration: Duration) async throws {
        let id = lock.withLock { () -> UInt64 in
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let isCancelled = lock.withLock {
                    if cancelled.remove(id) != nil { return true }
                    sleepers.append(Sleeper(id: id, duration: duration, continuation: continuation))
                    return false
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let sleeper = lock.withLock { () -> Sleeper? in
                if let index = sleepers.firstIndex(where: { $0.id == id }) { return sleepers.remove(at: index) }
                cancelled.insert(id)
                return nil
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// The durations being slept now, in the order they began.
    public var pending: [Duration] { lock.withLock { sleepers.map(\.duration) } }

    /// Wait until something sleeps for `duration`, then end that sleep. Returns `false` if nothing
    /// did within ten seconds.
    @discardableResult
    public func finish(_ duration: Duration) async -> Bool {
        await eventually {
            let sleeper = self.lock.withLock { () -> Sleeper? in
                guard let index = self.sleepers.firstIndex(where: { $0.duration == duration }) else { return nil }
                return self.sleepers.remove(at: index)
            }
            sleeper?.continuation.resume()
            return sleeper != nil
        }
    }
}

/// Poll `condition` until it holds. Returns `false` if it does not within `limit`.
public func eventually(
    within limit: Duration = .seconds(10), _ condition: @Sendable () async throws -> Bool
) async rethrows -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return try await condition()
}
