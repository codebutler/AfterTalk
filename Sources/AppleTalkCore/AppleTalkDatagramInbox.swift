// AppleTalkDatagramInbox.swift
// AppleTalkCore
//
// The receiving side of a client that asks several questions over one transport, such as a zone
// inspection or a ping session.

import Utilities

/// Reads a transport in one loop and hands the datagrams to a caller that waits with deadlines.
///
/// The transport then never has two reads pending, and a deadline does not depend on whether its
/// `readDDP()` can be broken off.
final class AppleTalkDatagramInbox: Sendable {
    private let io: any AppleTalkDatagramIO
    private let queue: DatagramQueue

    private struct State {
        var reader: Task<Void, Never>?
    }

    private let state = Locked(State())

    /// - Parameter capacity: Datagrams kept while the caller does something else. When there are more,
    ///   the newest are dropped: replies to the caller's question come first.
    init(io: any AppleTalkDatagramIO, capacity: Int = 4096) {
        self.io = io
        self.queue = DatagramQueue(capacity: capacity, whenFull: .dropNewest)
    }

    deinit { state.withLock { $0.reader }?.cancel() }

    /// Starts reading. Returns once the loop runs, so that a question sent right afterwards does not
    /// wait for it.
    func start() async {
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            let isFirst: Bool = state.withLock { state in
                guard state.reader == nil, !queue.isClosed else { return false }
                state.reader = Task(priority: .userInitiated) { [io, queue] in
                    started.resume()
                    await Self.read(from: io, into: queue)
                }
                return true
            }
            if !isFirst { started.resume() }
        }
    }

    private static func read(from io: any AppleTalkDatagramIO, into queue: DatagramQueue) async {
        while !Task.isCancelled {
            do {
                if let datagram = try await io.readDDP() {
                    queue.push(datagram)
                } else {
                    // A transport that cannot wait returns at once.
                    try await Task.sleep(for: .milliseconds(1))
                }
            } catch {
                queue.close(keepingQueued: true)
                return
            }
        }
    }

    /// The next datagram, or `nil` at the deadline, when the caller is cancelled and after the end.
    /// A datagram that has arrived already is returned even then.
    func next(until deadline: ContinuousClock.Instant) async -> AppleTalkDatagram? {
        if let queued = queue.popQueued() { return queued }
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero, !Task.isCancelled else { return nil }
        return try? await queue.pop(waitingAtMost: remaining)
    }

    /// Everything that has arrived and was not read yet.
    func drainBuffered() -> [AppleTalkDatagram] {
        var datagrams: [AppleTalkDatagram] = []
        while let datagram = queue.popQueued() { datagrams.append(datagram) }
        return datagrams
    }

    /// Stops reading and ends a wait in `next(until:)`.
    func stop() {
        _ = endReading()
    }

    /// Like `stop()`, and returns when no read of the transport is pending any more, so that the
    /// caller can start another inbox on it.
    func stopAndWait() async {
        await endReading()?.value
    }

    private func endReading() -> Task<Void, Never>? {
        let ended: Task<Void, Never>? = state.withLock { state in
            defer { state.reader = nil }
            return state.reader
        }
        ended?.cancel()
        queue.close(keepingQueued: true)
        return ended
    }
}
