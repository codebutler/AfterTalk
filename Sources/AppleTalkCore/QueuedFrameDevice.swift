#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// A frame device fed by its owner instead of a file descriptor: a port on
/// a host's virtual LAN, or an in-process hub in tests.
///
/// The owner hands received frames to `deliver(_:)`; frames the stack sends go
/// to the `transmit` closure. Readers never spin: `waitForFrames(until:)`
/// parks the calling task until a frame is delivered, its deadline passes or
/// it is cancelled, so an idle station costs nothing between frames.
public final class QueuedFrameDevice: RawFrameDevice, @unchecked Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<Bool, any Error>
        let timer: Task<Void, Never>?
    }

    private let lock = FrameDeviceLock()
    private let transmit: @Sendable (Data) -> Void
    private let capacity: Int
    private var queue: [Data] = []
    private var dropped = 0
    private var waiters: [UInt64: Waiter] = [:]
    /// Waits cancelled before they parked (the cancellation handler can run
    /// before the operation registers its continuation).
    private var cancelledBeforePark: Set<UInt64> = []
    private var nextWaiterID: UInt64 = 0
    private var closed = false

    /// - Parameter capacity: frames held while nobody reads (an RX ring):
    ///   past it the oldest is dropped, so a port nobody drains, or a flood,
    ///   cannot grow without bound.
    public init(capacity: Int = 512, transmit: @escaping @Sendable (Data) -> Void) {
        self.capacity = max(1, capacity)
        self.transmit = transmit
    }

    /// Frames dropped because the queue was full.
    public var droppedFrames: Int { lock.withLock { dropped } }

    /// Queue one received frame and wake every waiting reader.
    public func deliver(_ frame: Data) {
        let woken: [Waiter] = lock.withLock {
            guard !closed else { return [] }
            if queue.count >= capacity {
                queue.removeFirst(queue.count - capacity + 1)
                dropped += 1
            }
            queue.append(frame)
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in woken {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    public func readFrames() throws -> [Data] {
        try lock.withLock {
            if closed { throw AppleTalkIOError.deviceClosed }
            defer { queue.removeAll() }
            return queue
        }
    }

    public func writeFrame(_ frame: Data) throws {
        let isClosed = lock.withLock { closed }
        if isClosed { throw AppleTalkIOError.deviceClosed }
        transmit(frame)
    }

    /// Close the port: pending frames are dropped and waiting readers get
    /// `AppleTalkIOError.deviceClosed`.
    public func close() {
        let woken: [Waiter] = lock.withLock {
            closed = true
            queue.removeAll()
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in woken {
            waiter.timer?.cancel()
            waiter.continuation.resume(throwing: AppleTalkIOError.deviceClosed)
        }
    }

    public func waitForFrames(until deadline: ContinuousClock.Instant?) async throws -> Bool {
        let id: UInt64 = lock.withLock {
            nextWaiterID += 1
            return nextWaiterID
        }
        // A wait that was already woken can still be cancelled before it returns.
        defer { lock.withLock { _ = cancelledBeforePark.remove(id) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Error>) in
                let outcome: FrameWaitOutcome = lock.withLock {
                    if closed { return .closed }
                    if !queue.isEmpty { return .ready }
                    if cancelledBeforePark.remove(id) != nil { return .cancelled }
                    if let deadline, deadline <= .now { return .ready }
                    let timer = deadline.map { deadline in
                        Task { [weak self] in
                            guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
                            self?.wake(id, with: .success(true))
                        }
                    }
                    waiters[id] = Waiter(continuation: continuation, timer: timer)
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
        let waiter: Waiter? = lock.withLock {
            if let waiter = waiters.removeValue(forKey: id) { return waiter }
            if rememberIfUnparked { cancelledBeforePark.insert(id) }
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

/// The device's lock. WASI has no threads, so there it is a no-op.
final class FrameDeviceLock: @unchecked Sendable {
    #if os(WASI)
    func withLock<T>(_ body: () throws -> T) rethrows -> T { try body() }
    #else
    private let lock = NSLock()
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
    #endif
}
