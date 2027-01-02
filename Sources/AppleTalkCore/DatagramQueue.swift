// DatagramQueue.swift
// AppleTalkCore
//
// The receive queue behind every DDP reader: the sockets of an `AppleTalkNode` or `AppleTalkSocketHost`,
// `readDDP()` of the transport services, and `AppleTalkDatagramInbox`.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// How a pop ended when it tried to park. File scope, not local to the
/// closure: Swift 6.2.1 on macOS crashes generating IR for a closure-local
/// enum here (see `FrameWaitOutcome`).
private enum DatagramWaitOutcome {
    case parked, ready(AppleTalkDatagram), closed, cancelled
}

/// A bounded FIFO of datagrams. Readers are served in turn, and each waits for its own time only.
///
/// DDP is a best-effort service (*Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-3), so a full queue drops
/// a datagram instead of holding up the link.
public final class DatagramQueue: Sendable {
    /// Which datagram a full queue gives up.
    public enum OverflowPolicy: Sendable {
        case dropOldest
        /// Like a network interface whose receive ring is full.
        case dropNewest
    }

    /// Datagrams a transport service holds for a caller that reads too slowly.
    public static let serviceCapacity = 1024
    /// How long `readDDP()` of a transport service waits. It matches the read timeout of a BPF
    /// device, so a polling caller neither spins nor blocks.
    static let serviceReadWait: Duration = .milliseconds(20)

    private struct Waiter {
        let id: UInt64
        /// Resumed with `nil` when the reader's time is up.
        let continuation: CheckedContinuation<AppleTalkDatagram?, any Error>
        var timer: Task<Void, Never>?
    }

    private struct State {
        var items: [AppleTalkDatagram] = []
        var head = 0
        var waiters: [Waiter] = []
        var nextWaiter: UInt64 = 0
        var cancelledBeforePark: Set<UInt64> = []
        var closed = false
        var droppedCount = 0

        mutating func take() -> AppleTalkDatagram? {
            guard head < items.count else { return nil }
            let datagram = items[head]
            head += 1
            if head == items.count {
                items.removeAll(keepingCapacity: true)
                head = 0
            }
            return datagram
        }
    }

    private let state = Locked(State())
    private let capacity: Int
    private let whenFull: OverflowPolicy
    private let sleep: @Sendable (Duration) async throws -> Void

    public convenience init(capacity: Int, whenFull: OverflowPolicy = .dropOldest) {
        self.init(capacity: capacity, whenFull: whenFull, sleep: { try await Task.sleep(for: $0) })
    }

    /// - Parameter sleep: Times the readers' waits. Tests pass their own to control the clock.
    init(
        capacity: Int,
        whenFull: OverflowPolicy = .dropOldest,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.capacity = max(1, capacity)
        self.whenFull = whenFull
        self.sleep = sleep
    }

    /// Datagrams given up because the queue was full.
    public var dropped: Int { state.withLock { $0.droppedCount } }
    public var isClosed: Bool { state.withLock { $0.closed } }
    public var count: Int { state.withLock { $0.items.count - $0.head } }
    /// Readers waiting now.
    var waitingReaders: Int { state.withLock { $0.waiters.count } }

    public func push(_ datagram: AppleTalkDatagram) {
        let reader: Waiter? = state.withLock { state in
            guard !state.closed else { return nil }
            if !state.waiters.isEmpty {
                return state.waiters.removeFirst()
            }
            if state.items.count - state.head >= capacity {
                state.droppedCount += 1
                if whenFull == .dropNewest { return nil }
                state.head += 1
            }
            state.items.append(datagram)
            if state.head > 64, state.head * 2 > state.items.count {
                state.items.removeFirst(state.head)
                state.head = 0
            }
            return nil
        }
        reader?.timer?.cancel()
        reader?.continuation.resume(returning: datagram)
    }

    /// Take a queued datagram without waiting.
    public func popQueued() -> AppleTalkDatagram? {
        state.withLock { $0.take() }
    }

    /// Wait for a datagram until there is one, the task is cancelled or the queue is closed.
    public func pop() async throws -> AppleTalkDatagram {
        // Only a time limit or `reset()` ends a wait without a datagram.
        guard let datagram = try await wait(atMost: nil) else { throw AppleTalkIOError.deviceClosed }
        return datagram
    }

    /// Wait for a datagram for at most `limit`. Returns `nil` when the time is up.
    public func pop(waitingAtMost limit: Duration) async throws -> AppleTalkDatagram? {
        try await wait(atMost: limit)
    }

    /// The next datagram for `readDDP()` of a transport service: `nil` after ``serviceReadWait``,
    /// and also when the task is cancelled or the service is closed meanwhile.
    func popForService() async -> AppleTalkDatagram? {
        if let queued = popQueued() { return queued }
        return try? await wait(atMost: Self.serviceReadWait)
    }

    private func wait(atMost limit: Duration?) async throws -> AppleTalkDatagram? {
        let id: UInt64 = try state.withLock { state in
            if state.closed, state.head == state.items.count { throw AppleTalkIOError.deviceClosed }
            state.nextWaiter += 1
            return state.nextWaiter
        }
        defer { state.withLock { _ = $0.cancelledBeforePark.remove(id) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AppleTalkDatagram?, any Error>) in
                let outcome: DatagramWaitOutcome = state.withLock { state in
                    if let datagram = state.take() { return .ready(datagram) }
                    if state.closed { return .closed }
                    if state.cancelledBeforePark.contains(id) { return .cancelled }
                    let timer = limit.map { limit in
                        Task { [weak self, sleep] in
                            guard (try? await sleep(limit)) != nil else { return }
                            self?.removeWaiter(id)?.continuation.resume(returning: nil)
                        }
                    }
                    state.waiters.append(Waiter(id: id, continuation: continuation, timer: timer))
                    return .parked
                }
                switch outcome {
                case .parked: break
                case .ready(let datagram): continuation.resume(returning: datagram)
                case .closed: continuation.resume(throwing: AppleTalkIOError.deviceClosed)
                case .cancelled: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let parked = removeWaiter(id, rememberIfUnparked: true)
            parked?.timer?.cancel()
            parked?.continuation.resume(throwing: CancellationError())
        }
    }

    private func removeWaiter(_ id: UInt64, rememberIfUnparked: Bool = false) -> Waiter? {
        state.withLock { state in
            if let index = state.waiters.firstIndex(where: { $0.id == id }) {
                return state.waiters.remove(at: index)
            }
            if rememberIfUnparked { state.cancelledBeforePark.insert(id) }
            return nil
        }
    }

    /// Drop everything queued and end every timed wait with `nil`. The queue stays usable, for a
    /// service that can be opened again.
    public func reset() {
        for waiter in endWaits(closing: false, keepingQueued: false) {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: nil)
        }
    }

    /// Take no more datagrams and end every wait with `AppleTalkIOError.deviceClosed`.
    /// - Parameter keepingQueued: Let readers still take what arrived before.
    public func close(keepingQueued: Bool = false) {
        for waiter in endWaits(closing: true, keepingQueued: keepingQueued) {
            waiter.timer?.cancel()
            waiter.continuation.resume(throwing: AppleTalkIOError.deviceClosed)
        }
    }

    private func endWaits(closing: Bool, keepingQueued: Bool) -> [Waiter] {
        state.withLock { state in
            if closing { state.closed = true }
            if !keepingQueued {
                state.items.removeAll()
                state.head = 0
            }
            defer { state.waiters.removeAll() }
            return state.waiters
        }
    }
}
