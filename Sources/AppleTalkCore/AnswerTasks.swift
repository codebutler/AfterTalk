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
final class AnswerTasks: Sendable {
    /// Answers under way at a time. An answer normally takes less than a millisecond, so with more than these, the
    /// oldest is one that gets nowhere, and is given up.
    static let limit = 64

    private struct State {
        var running: [(id: UInt64, task: Task<Void, Never>)] = []
        var nextID: UInt64 = 0
    }

    private let state = Locked(State())

    func run(_ send: @escaping @Sendable () async -> Void) {
        let oldest: Task<Void, Never>? = state.withLock { state in
            let id = state.nextID
            state.nextID &+= 1
            // The lock is held until the task is in the list, so it can't end before that.
            state.running.append((id, Task {
                if !Task.isCancelled { await send() }
                self.state.withLock { state in state.running.removeAll { $0.id == id } }
            }))
            return state.running.count > Self.limit ? state.running.removeFirst().task : nil
        }
        oldest?.cancel()
    }

    func cancelAll() {
        let all = state.withLock { state in
            defer { state.running = [] }
            return state.running
        }
        for (_, task) in all { task.cancel() }
    }
}
