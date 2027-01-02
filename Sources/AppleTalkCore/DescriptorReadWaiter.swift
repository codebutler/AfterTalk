#if !os(WASI)
import Dispatch
import Foundation
import Utilities
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Lets readers of a non-blocking file descriptor sleep until it has something to read.
///
/// The raw Ethernet devices (`BPFDevice`, `AFPacketDevice`, `UDPEthernetDevice`) read with
/// `O_NONBLOCK`, so a reader that finds nothing must wait somewhere, or it spins. They implement
/// ``RawFrameDevice/waitForFrames(until:)`` with this.
///
/// The `DispatchSourceRead` (kqueue on macOS, epoll on Linux) is only made by the first wait, and
/// sleeps while nobody waits. A device read through ``RawFrameSource``, which watches the
/// descriptor itself, never makes one.
final class DescriptorReadWaiter: Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<Bool, any Error>
        let timer: Task<Void, Never>?
    }

    private let label: String

    private struct State {
        var descriptor: Int32
        var source: SourceBox<any DispatchSourceRead>?
        var isSuspended = false
        var waiters: [UInt64: Waiter] = [:]
        /// Waits cancelled before they parked: the cancellation handler can run before the operation
        /// registers its continuation.
        var cancelledBeforePark: Set<UInt64> = []
        var nextID: UInt64 = 0

        /// Makes the source watch the descriptor, if there is one that pauses.
        /// - Returns: `false` if there is no source yet.
        mutating func resumeSource() -> Bool {
            guard let source else { return false }
            if isSuspended {
                isSuspended = false
                source.value.resume()
            }
            return true
        }

        mutating func suspendSource() {
            guard let source, !isSuspended else { return }
            isSuspended = true
            source.value.suspend()
        }
    }
    private let state: Locked<State>

    /// - Parameter descriptor: Closed by ``close()``, not by the caller.
    init(descriptor: Int32, label: String) {
        state = Locked(State(descriptor: descriptor))
        self.label = label
    }

    deinit {
        close()
    }

    /// Suspends until the descriptor is readable, `deadline` passes (`nil`: no deadline) or the task
    /// is cancelled. Always returns `true`: the caller should read again.
    ///
    /// - Throws: `AppleTalkIOError.deviceClosed` once ``close()`` was called.
    func wait(until deadline: ContinuousClock.Instant?) async throws -> Bool {
        let id: UInt64 = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        defer { state.withLock { _ = $0.cancelledBeforePark.remove(id) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Error>) in
                let outcome: DescriptorWaitOutcome = state.withLock { state in
                    if state.descriptor < 0 { return .closed }
                    if state.cancelledBeforePark.remove(id) != nil { return .cancelled }
                    if Self.isReadableNow(state.descriptor) { return .ready }
                    if let deadline, deadline <= .now { return .ready }

                    let timer = deadline.map { deadline in
                        Task { [weak self] in
                            guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
                            self?.wake(id, with: .success(true))
                        }
                    }
                    state.waiters[id] = Waiter(continuation: continuation, timer: timer)
                    if !state.resumeSource() { state.source = startSource(on: state.descriptor) }
                    return .parked
                }
                switch outcome {
                case .parked:
                    break
                case .ready:
                    continuation.resume(returning: true)
                case .closed:
                    continuation.resume(throwing: AppleTalkIOError.deviceClosed)
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            wake(id, with: .failure(CancellationError()), rememberIfUnparked: true)
        }
    }

    /// Closes the descriptor and fails every wait with `AppleTalkIOError.deviceClosed`.
    func close() {
        let (openDescriptor, activeSource, wasSuspended, pending) = state.withLock { state in
            let old = (state.descriptor, state.source, state.isSuspended, Array(state.waiters.values))
            state.descriptor = -1
            state.source = nil
            state.isSuspended = false
            state.waiters.removeAll()
            return old
        }
        for waiter in pending {
            waiter.timer?.cancel()
            waiter.continuation.resume(throwing: AppleTalkIOError.deviceClosed)
        }
        if let activeSource {
            // GCD must stop watching the descriptor before it is closed, so its cancel handler
            // closes it. That handler only runs on a source that is not suspended.
            if wasSuspended { activeSource.value.resume() }
            activeSource.value.cancel()
        } else {
            Self.closeDescriptor(openDescriptor)
        }
    }

    private func startSource(on watched: Int32) -> SourceBox<any DispatchSourceRead> {
        let made = DispatchSource.makeReadSource(
            fileDescriptor: watched,
            queue: DispatchQueue(label: label, qos: .userInteractive)
        )
        made.setEventHandler { [weak self] in self?.wakeAll() }
        made.setCancelHandler { Self.closeDescriptor(watched) }
        made.resume()
        return SourceBox(made)
    }

    private func wakeAll() {
        let woken: [Waiter] = state.withLock { state in
            defer { state.waiters.removeAll() }
            state.suspendSource()
            return Array(state.waiters.values)
        }
        for waiter in woken {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    private func wake(_ id: UInt64, with result: Result<Bool, any Error>, rememberIfUnparked: Bool = false) {
        let waiter: Waiter? = state.withLock { state in
            guard let waiter = state.waiters.removeValue(forKey: id) else {
                if rememberIfUnparked { state.cancelledBeforePark.insert(id) }
                return nil
            }
            if state.waiters.isEmpty { state.suspendSource() }
            return waiter
        }
        guard let waiter else { return }
        waiter.timer?.cancel()
        waiter.continuation.resume(with: result)
    }

    private static func isReadableNow(_ descriptor: Int32) -> Bool {
        var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = unsafe poll(&entry, 1, 0)
        return ready > 0 && (entry.revents & Int16(POLLIN | POLLERR | POLLHUP)) != 0
    }

    private static func closeDescriptor(_ descriptor: Int32) {
        guard descriptor >= 0 else { return }
        #if canImport(Darwin)
        _ = Darwin.close(descriptor)
        #elseif canImport(Glibc)
        _ = Glibc.close(descriptor)
        #endif
    }
}

/// How a wait ended when it tried to park. Declared at file scope: Swift 6.2 on macOS crashes when
/// such an enum is local to the continuation closure.
private enum DescriptorWaitOutcome {
    case parked
    case ready
    case closed
    case cancelled
}
#endif // !os(WASI)
