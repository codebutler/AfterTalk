// AnswerTasks.swift
// AppleTalkCore
//
// - Inside AppleTalk, Second Edition (1990), Chapter 2: AppleTalk Address Resolution Protocol (requests, p. 2-10)
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (the tuple's address, p. 7-15)

import Utilities

/// Sends a node's answers to lookups and echoes, each in a task of its own.
///
/// The address to answer comes from the question, so it may not exist. Looking for its hardware address then takes
/// a second (Ch. 2 p. 2-10), and the answers to everybody else must not wait for that.
final class AnswerTasks: @unchecked Sendable {
    /// Answers under way at a time. An answer normally takes less than a millisecond, so with more than these, the
    /// oldest is one that gets nowhere, and is given up.
    static let limit = 64

    private let lock = PlatformLock()
    private var running: [(id: UInt64, task: Task<Void, Never>)] = []
    private var nextID: UInt64 = 0

    func run(_ send: @escaping @Sendable () async -> Void) {
        let oldest: Task<Void, Never>? = lock.withLock {
            let id = nextID
            nextID &+= 1
            // The lock is held until the task is in the list, so it can't end before that.
            running.append((id, Task {
                if !Task.isCancelled { await send() }
                self.lock.withLock { self.running.removeAll { $0.id == id } }
            }))
            return running.count > Self.limit ? running.removeFirst().task : nil
        }
        oldest?.cancel()
    }

    func cancelAll() {
        let all = lock.withLock {
            defer { running = [] }
            return running
        }
        for (_, task) in all { task.cancel() }
    }
}
