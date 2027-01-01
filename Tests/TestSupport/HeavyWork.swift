// HeavyWork.swift
// TestSupport

import Dispatch

/// Runs work that computes for a second or more on threads of its own.
///
/// Swift's shared threads are one per core, and a test that computes without a pause keeps one of them for
/// all that time. Three such tests stop every other test of the process on a machine with three cores, also
/// those that wait for an answer with a deadline.
public func onOwnThreads<Result: Sendable>(_ work: @Sendable () async throws -> Result) async rethrows -> Result {
    try await withTaskExecutorPreference(HeavyWorkExecutor.shared) { try await work() }
}

/// Hands each job to a concurrent queue, which makes as many threads as it needs. The low priority leaves the
/// cores to the tests with deadlines.
private final class HeavyWorkExecutor: TaskExecutor {
    static let shared = HeavyWorkExecutor()
    private let queue = DispatchQueue(label: "com.codebutler.aftertalk.tests.heavy", qos: .utility, attributes: .concurrent)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        queue.async { job.runSynchronously(on: executor) }
    }
}
