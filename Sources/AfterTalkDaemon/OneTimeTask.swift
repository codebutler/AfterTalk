// OneTimeTask.swift
// AfterTalkDaemon

#if !os(WASI)

import Synchronization

/// Work that runs once, however many callers ask for it. All of them wait until it is done.
///
/// A connection that owns its event loop needs this to close. The loop ends with the first close, and a
/// second one would wait for ever: SwiftNIO drops what is given to a loop that has ended.
final class OneTimeTask: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    func run(_ body: @escaping @Sendable () async -> Void) async {
        let running = task.withLock { task in
            if let task { return task }
            // Detached, so that the first caller's cancellation or priority does not matter to the others.
            let new = Task.detached { await body() }
            task = new
            return new
        }
        await running.value
    }
}

#endif
