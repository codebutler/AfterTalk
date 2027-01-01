// ServiceRunner.swift
// AfterTalkGUI

import Foundation

/// Why a service can't start with its current settings, in words for the user.
struct StartProblem: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

/// Starts and stops one service, whatever the order and speed of the user's clicks.
///
/// Every start is a ``Run``: one task that starts the servers, watches them, and has stopped them
/// all when it ends. Runs never overlap. A new one begins when the previous one has closed its
/// ports, and a run that is no longer wanted can't change what the service shows.
///
/// A service owns one runner for each thing that can be switched on. It sets its own `isStarting`
/// and `isRunning`: before ``start(_:ended:)``, in the run once the servers are up, after
/// ``stop(then:)``, and in `ended`.
@MainActor
final class ServiceRunner {
    /// One start of the service, until it is stopped, fails or ends by itself.
    @MainActor
    final class Run {
        /// `false` as soon as the service is stopped or started again.
        fileprivate(set) var isWanted = true
        private var hasEnded = false
        private var parts: [@MainActor () async -> Void] = []
        private var stopping: Task<Void, Never>?
        private var wakeUp: CheckedContinuation<Void, Never>?

        fileprivate init() {}

        /// Says how to stop something this run is about to start or has opened.
        ///
        /// Everything added is stopped when the run ends, the last part first. If the service is
        /// stopped earlier, that also happens at once, so a server that is still starting gives up.
        /// `part` can therefore be called twice, one call after the other. The second one stops what
        /// a start that finished late has opened.
        func onStop(_ part: @escaping @MainActor () async -> Void) {
            parts.append(part)
        }

        /// Throws `CancellationError` if the service was stopped. Call it after every `await` that
        /// is followed by a change to the service.
        func checkWanted() throws {
            guard isWanted else { throw CancellationError() }
        }

        /// Reads the state of the servers now and then, and returns when the run is over.
        ///
        /// `show` is only called while the run is wanted.
        func poll<State>(
            every interval: Duration = .milliseconds(500),
            read: @MainActor () async -> State,
            show: @MainActor (State) -> Void
        ) async {
            while isWanted, !hasEnded {
                let state = await read()
                guard isWanted, !hasEnded else { return }
                show(state)
                // A stop cancels the task, which ends the sleep.
                try? await Task.sleep(for: interval)
            }
        }

        /// Returns when the run is over.
        func untilStopped() async {
            guard isWanted, !hasEnded else { return }
            await withCheckedContinuation { wakeUp = $0 }
        }

        /// Ends the run from inside the service, for example because its connection was closed.
        func end() {
            hasEnded = true
            wakeUp?.resume()
            wakeUp = nil
        }

        fileprivate func cancel() {
            isWanted = false
            end()
        }

        /// Stops all parts, after an earlier call has finished.
        ///
        /// Two calls overlap when a stop comes as a start finishes. A SwiftNIO server hangs if it is
        /// stopped twice at once, because the second stop ends the event loop that the first waits for.
        fileprivate func stopParts() async {
            let earlier = stopping
            let task = Task { @MainActor in
                await earlier?.value
                for part in parts.reversed() { await part() }
            }
            stopping = task
            await task.value
        }

        /// Stops all parts for the last time and lets go of them. A server that reports to its run
        /// would otherwise keep the run, and with it itself, in memory.
        fileprivate func finish() async {
            await stopParts()
            parts = []
        }
    }

    private var current: Run?
    /// The latest run, or the stopping of it. The next run waits for this.
    private var latest: Task<Void, Never>?
    /// Counts starts and stops, so that `then` of an earlier stop stays silent.
    private var changes: UInt64 = 0
    /// The stops of all services that are not finished.
    private static var unfinishedStops: [UInt64: Task<Void, Never>] = [:]
    private static var stopCount: UInt64 = 0

    /// Whether the service was started and has neither been stopped nor ended.
    var isActive: Bool { current != nil }

    /// Starts the service. A run that is still active is stopped first.
    ///
    /// - Parameters:
    ///   - body: Starts the servers and returns when the run is over, usually with
    ///     ``Run/poll(every:read:show:)`` or ``Run/untilStopped()``.
    ///   - ended: Called when `body` has thrown or returned by itself and everything is stopped.
    ///     The error is `nil` if it just ended. Not called after ``stop(then:)``.
    func start(
        _ body: @escaping @MainActor (Run) async throws -> Void,
        ended: @escaping @MainActor ((any Error)?) -> Void
    ) {
        if isActive { stop() }
        changes &+= 1
        let run = Run()
        let previous = latest
        current = run
        latest = Task { @MainActor in
            await previous?.value
            var failure: (any Error)?
            if run.isWanted {
                do {
                    try await body(run)
                } catch is CancellationError {
                    // Not an error: something that this run started was stopped.
                } catch {
                    failure = error
                }
            }
            await run.finish()
            guard run.isWanted else { return }
            self.current = nil
            ended(failure)
        }
    }

    /// Stops the service, also while it is starting.
    ///
    /// - Parameter then: Called when everything is stopped, unless the service was started or
    ///   stopped again in the meantime.
    func stop(then: @escaping @MainActor () -> Void = {}) {
        changes &+= 1
        let change = changes
        let run = current, running = latest
        current = nil
        run?.cancel()
        if run != nil { running?.cancel() }
        Self.stopCount &+= 1
        let number = Self.stopCount
        let stop = Task { @MainActor in
            await run?.stopParts()
            await running?.value
            if self.changes == change { then() }
            Self.unfinishedStops[number] = nil
        }
        latest = stop
        Self.unfinishedStops[number] = stop
    }

    /// Returns when every service that was told to stop has closed its ports.
    static func waitUntilAllStopped() async {
        while let stop = unfinishedStops.values.first { await stop.value }
    }

    /// Returns when the service, if it is being stopped, has closed its ports. While it runs, this
    /// waits until it ends.
    func waitUntilStopped() async {
        await latest?.value
    }
}
