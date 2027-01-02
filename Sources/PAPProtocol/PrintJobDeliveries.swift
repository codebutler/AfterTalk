// PrintJobDeliveries.swift
// PAPProtocol
//
// Lets a print server that is being stopped finish the jobs it has already accepted.

import Foundation
import Utilities

/// The jobs a print server has received completely and is now saving or passing on.
///
/// The sender counts such a job as printed: PAP confirms its last byte (*Inside AppleTalk, 2nd
/// Ed.*, Ch. 10, end of file) and LPR acknowledges its data file (RFC 1179 §6.3), both before
/// the job is saved. Nobody would send it again, so cancelling the connection must not cancel it.
final class PrintJobDeliveries: Sendable {
    private let running = Locked<[UUID: Task<Void, Never>]>([:])

    /// Runs `body` in a task that does not inherit the caller's cancellation.
    @discardableResult
    func start(_ body: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        // Held while the task is created, so that it cannot remove itself before it is stored.
        return running.withLock { running in
            let task = Task {
                await body()
                self.running.withLock { $0[id] = nil }
            }
            running[id] = task
            return task
        }
    }

    /// Returns once every job is delivered, including those that start meanwhile.
    func finishAll() async {
        while let task = running.withLock({ $0.values.first }) {
            await task.value
        }
    }
}
