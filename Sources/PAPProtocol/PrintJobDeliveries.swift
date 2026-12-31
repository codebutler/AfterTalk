// PrintJobDeliveries.swift
// PAPProtocol
//
// Lets a print server that is being stopped finish the jobs it has already accepted.

import Foundation

/// The jobs a print server has received completely and is now saving or passing on.
///
/// The sender counts such a job as printed: PAP confirms its last byte (*Inside AppleTalk, 2nd
/// Ed.*, Ch. 10, end of file) and LPR acknowledges its data file (RFC 1179 §6.3), both before
/// the job is saved. Nobody would send it again, so cancelling the connection must not cancel it.
///
/// `@unchecked` because `lock` guards the only mutable state.
final class PrintJobDeliveries: @unchecked Sendable {
    private let lock = NSLock()
    private var running: [UUID: Task<Void, Never>] = [:]

    /// Runs `body` in a task that does not inherit the caller's cancellation.
    @discardableResult
    func start(_ body: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        // Held while the task is created, so that it cannot remove itself before it is stored.
        return lock.withLock {
            let task = Task {
                await body()
                self.lock.withLock { self.running[id] = nil }
            }
            running[id] = task
            return task
        }
    }

    /// Returns once every job is delivered, including those that start meanwhile.
    func finishAll() async {
        while let task = lock.withLock({ running.values.first }) {
            await task.value
        }
    }
}
