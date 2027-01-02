#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// A frame device fed by its owner instead of a file descriptor: a port on
/// a host's virtual LAN, or an in-process hub in tests.
///
/// The owner hands received frames to `deliver(_:)`; frames the stack sends go
/// to the `transmit` closure. Readers never spin: `waitForFrames(until:)`
/// parks the calling task until a frame is delivered, its deadline passes or
/// it is cancelled, so an idle station costs nothing between frames.
public final class QueuedFrameDevice: RawFrameDevice, Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<Bool, any Error>
        let timer: Task<Void, Never>?
    }

    private struct State {
        var queue: [Data] = []
        var dropped = 0
        var waiters: [UInt64: Waiter] = [:]
        /// Waits cancelled before they parked (the cancellation handler can run
        /// before the operation registers its continuation).
        var cancelledBeforePark: Set<UInt64> = []
        var nextWaiterID: UInt64 = 0
        var closed = false
    }

    private let state = Locked(State())
    private let transmit: @Sendable (Data) -> Void
    private let capacity: Int

    /// - Parameter capacity: frames held while nobody reads (an RX ring):
    ///   past it the oldest is dropped, so a port nobody drains, or a flood,
    ///   cannot grow without bound.
    public init(capacity: Int = 512, transmit: @escaping @Sendable (Data) -> Void) {
        self.capacity = max(1, capacity)
        self.transmit = transmit
    }

    /// Frames dropped because the queue was full.
    public var droppedFrames: Int { state.withLock { $0.dropped } }

    /// Queue one received frame and wake every waiting reader.
    public func deliver(_ frame: Data) {
        let woken: [Waiter] = state.withLock { state in
            guard !state.closed else { return [] }
            if state.queue.count >= capacity {
                state.queue.removeFirst(state.queue.count - capacity + 1)
                state.dropped += 1
            }
            state.queue.append(frame)
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in woken {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    public func readFrames() throws -> [Data] {
        try state.withLock { state in
            if state.closed { throw AppleTalkIOError.deviceClosed }
            defer { state.queue.removeAll() }
            return state.queue
        }
    }

    public func writeFrame(_ frame: Data) throws {
        let isClosed = state.withLock { $0.closed }
        if isClosed { throw AppleTalkIOError.deviceClosed }
        transmit(frame)
    }

    /// Close the port: pending frames are dropped and waiting readers get
    /// `AppleTalkIOError.deviceClosed`.
    public func close() {
        let woken: [Waiter] = state.withLock { state in
            state.closed = true
            state.queue.removeAll()
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in woken {
            waiter.timer?.cancel()
            waiter.continuation.resume(throwing: AppleTalkIOError.deviceClosed)
        }
    }

    public func waitForFrames(until deadline: ContinuousClock.Instant?) async throws -> Bool {
        let id: UInt64 = state.withLock { state in
            state.nextWaiterID += 1
            return state.nextWaiterID
        }
        // A wait that was already woken can still be cancelled before it returns.
        defer { state.withLock { _ = $0.cancelledBeforePark.remove(id) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Error>) in
                let outcome: FrameWaitOutcome = state.withLock { state in
                    if state.closed { return .closed }
                    if !state.queue.isEmpty { return .ready }
                    if state.cancelledBeforePark.remove(id) != nil { return .cancelled }
                    if let deadline, deadline <= .now { return .ready }
                    let timer = deadline.map { deadline in
                        Task { [weak self] in
                            guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
                            self?.wake(id, with: .success(true))
                        }
                    }
                    state.waiters[id] = Waiter(continuation: continuation, timer: timer)
                    return .parked
                }
                switch outcome {
                case .parked: break
                case .ready: continuation.resume(returning: true)
                case .closed: continuation.resume(throwing: AppleTalkIOError.deviceClosed)
                case .cancelled: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            wake(id, with: .failure(CancellationError()), rememberIfUnparked: true)
        }
    }

    private func wake(_ id: UInt64, with result: Result<Bool, any Error>, rememberIfUnparked: Bool = false) {
        let waiter: Waiter? = state.withLock { state in
            if let waiter = state.waiters.removeValue(forKey: id) { return waiter }
            if rememberIfUnparked { state.cancelledBeforePark.insert(id) }
            return nil
        }
        guard let waiter else { return }
        waiter.timer?.cancel()
        waiter.continuation.resume(with: result)
    }
}

/// How a frame wait ended when it tried to park. Declared at file scope:
/// Swift 6.2.1 on macOS crashes in IR generation (`hashValue` of a local
/// enum) when this enum is local to the continuation closure.
private enum FrameWaitOutcome { case parked, ready, closed, cancelled }
