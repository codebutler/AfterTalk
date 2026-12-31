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
public final class DatagramQueue: @unchecked Sendable {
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

    private let lock = PlatformLock()
    private let capacity: Int
    private let whenFull: OverflowPolicy
    private let sleep: @Sendable (Duration) async throws -> Void
    private var items: [AppleTalkDatagram] = []
    private var head = 0
    private var waiters: [Waiter] = []
    private var nextWaiter: UInt64 = 0
    private var cancelledBeforePark: Set<UInt64> = []
    private var closed = false
    private var droppedCount = 0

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
    public var dropped: Int { lock.withLock { droppedCount } }
    public var isClosed: Bool { lock.withLock { closed } }
    public var count: Int { lock.withLock { items.count - head } }
    /// Readers waiting now.
    var waitingReaders: Int { lock.withLock { waiters.count } }

    public func push(_ datagram: AppleTalkDatagram) {
        let reader: Waiter? = lock.withLock {
            guard !closed else { return nil }
            if !waiters.isEmpty {
                return waiters.removeFirst()
            }
            if items.count - head >= capacity {
                droppedCount += 1
                if whenFull == .dropNewest { return nil }
                head += 1
            }
            items.append(datagram)
            if head > 64, head * 2 > items.count {
                items.removeFirst(head)
                head = 0
            }
            return nil
        }
        reader?.timer?.cancel()
        reader?.continuation.resume(returning: datagram)
    }

    private func takeLocked() -> AppleTalkDatagram? {
        guard head < items.count else { return nil }
        let datagram = items[head]
        head += 1
        if head == items.count {
            items.removeAll(keepingCapacity: true)
            head = 0
        }
        return datagram
    }

    /// Take a queued datagram without waiting.
    public func popQueued() -> AppleTalkDatagram? {
        lock.withLock { takeLocked() }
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
        let id: UInt64 = try lock.withLock {
            if closed, head == items.count { throw AppleTalkIOError.deviceClosed }
            nextWaiter += 1
            return nextWaiter
        }
        defer { lock.withLock { _ = cancelledBeforePark.remove(id) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AppleTalkDatagram?, any Error>) in
                let outcome: DatagramWaitOutcome = lock.withLock {
                    if let datagram = takeLocked() { return .ready(datagram) }
                    if closed { return .closed }
                    if cancelledBeforePark.contains(id) { return .cancelled }
                    let timer = limit.map { limit in
                        Task { [weak self, sleep] in
                            guard (try? await sleep(limit)) != nil else { return }
                            self?.removeWaiter(id)?.continuation.resume(returning: nil)
                        }
                    }
                    waiters.append(Waiter(id: id, continuation: continuation, timer: timer))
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
        lock.withLock {
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                return waiters.remove(at: index)
            }
            if rememberIfUnparked { cancelledBeforePark.insert(id) }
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
        lock.withLock {
            if closing { closed = true }
            if !keepingQueued {
                items.removeAll()
                head = 0
            }
            defer { waiters.removeAll() }
            return waiters
        }
    }
}
