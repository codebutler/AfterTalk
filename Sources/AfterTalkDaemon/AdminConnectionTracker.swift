// AdminConnectionTracker.swift
// AfterTalkDaemon

#if !os(WASI)

import Foundation
import NIOCore

/// Open connections of one admin listener and the tasks that serve them.
///
/// A listener must end them before it shuts its event loops down. A task that uses a channel
/// afterwards waits forever, because its call never reaches the event loop, and SwiftNIO reports
/// the lost promise as a fatal error in debug builds.
final class AdminConnectionTracker: @unchecked Sendable {
    /// Longest wait for tasks in ``shutDown()``. A request that itself stops the listener cannot
    /// finish before it.
    private static let shutdownTimeout: Duration = .seconds(5)

    private let lock = NSLock()
    private var channels: [ObjectIdentifier: any Channel] = [:]
    private var runningTasks = 0

    /// Remembers an accepted connection until it closes.
    func add(_ channel: any Channel) {
        let id = ObjectIdentifier(channel)
        lock.withLock { channels[id] = channel }
        channel.closeFuture.whenComplete { [self] _ in
            lock.withLock { _ = channels.removeValue(forKey: id) }
        }
    }

    /// Runs `work` in a task that ``shutDown()`` waits for.
    func run(_ work: @escaping @Sendable () async -> Void) {
        lock.withLock { runningTasks += 1 }
        Task {
            await work()
            lock.withLock { runningTasks -= 1 }
        }
    }

    /// Closes all connections and waits until their tasks have ended. Call it after the listening
    /// channel has closed and before the event loops shut down.
    func shutDown() async {
        for channel in lock.withLock({ Array(channels.values) }) {
            try? await channel.close().get()
        }
        let deadline = ContinuousClock.now + Self.shutdownTimeout
        while lock.withLock({ runningTasks > 0 }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

#endif
