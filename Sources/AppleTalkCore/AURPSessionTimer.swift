// AURPSessionTimer.swift
// AppleTalkCore
//
// The one timer that drives an `AURPPeerSession`, for `AURPTunnelService` and the router's AURP port.

/// Wakes the owner of an ``AURPPeerSession`` when the session has something to do.
///
/// That is a retransmission, a `Tickle`, the last-heard-from timeout or a reopen (RFC 1504).
///
/// The owner re-arms it after each step of the session, and calls ``fired()`` when it was woken.
public struct AURPSessionTimer {
    private var task: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?

    public init() {}

    /// Wake the owner at `next`. `nil` means that nothing is due any more.
    public mutating func arm(for next: ContinuousClock.Instant?, wake: @escaping @Sendable () async -> Void) {
        guard let next else {
            cancel()
            return
        }
        // An earlier wake-up is harmless: it finds nothing due and re-arms.
        if let deadline, deadline <= next { return }
        task?.cancel()
        deadline = next
        task = Task {
            try? await Task.sleep(for: max(.zero, next - .now))
            guard !Task.isCancelled else { return }
            await wake()
        }
    }

    /// Note that the wake-up came, so that the next ``arm(for:wake:)`` sets a new one.
    public mutating func fired() {
        deadline = nil
    }

    public mutating func cancel() {
        task?.cancel()
        task = nil
        deadline = nil
    }
}
