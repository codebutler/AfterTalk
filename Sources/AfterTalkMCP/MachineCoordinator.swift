// MachineCoordinator.swift
// AfterTalkMCP
//
// Per-target-Mac async serialization and optional vintage-hardware pacing actor.
// Cooperative-multitasking Classic Macs (System 7-9 on 68k/PPC) can wedge if
// hit with concurrent bursts of AFP, PPC, or ANA calls; MachineCoordinator
// ensures single-flight execution per target key with optional inter-op pacing.

#if !os(WASI)
import Foundation

/// Serializes MCP operations per target Classic Mac key (e.g. session ID,
/// AppleTalk address, or hostname) with optional gentle pacing.
public actor MachineCoordinator {
    /// The operations that wait for one Mac.
    private struct QueueState {
        var isRunning: Bool = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        var lastCompletedAt: ContinuousClock.Instant? = nil
    }

    private var queues: [String: QueueState] = [:]
    private var defaultPacingMilliseconds: Int

    public init(pacingMilliseconds: Int = 0) {
        self.defaultPacingMilliseconds = max(0, pacingMilliseconds)
    }

    /// Executes `operation` exclusively for `machineKey`, awaiting any in-flight
    /// operation targeting the same Classic Mac and applying optional pacing.
    public func withExclusiveAccess<T: Sendable>(
        for machineKey: String,
        pacingMilliseconds: Int? = nil,
        operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        let key = machineKey.lowercased()
        await acquire(key: key, pacingMs: pacingMilliseconds ?? defaultPacingMilliseconds)
        defer { release(key: key) }
        return try await operation()
    }

    /// Whether nothing runs for `machineKey`, and nothing has for `time`.
    func isIdle(_ machineKey: String, for time: Duration) -> Bool {
        guard let state = queues[machineKey.lowercased()] else { return true }
        return !state.isRunning && state.lastCompletedAt.map { ContinuousClock.now - $0 >= time } ?? true
    }

    private func acquire(key: String, pacingMs: Int) async {
        var state = queues[key] ?? QueueState()
        if state.isRunning {
            await withCheckedContinuation { continuation in
                state.waiters.append(continuation)
                queues[key] = state
            }
        } else {
            state.isRunning = true
            queues[key] = state
        }

        if pacingMs > 0, let last = queues[key]?.lastCompletedAt {
            let elapsed = ContinuousClock.now - last
            let desired = Duration.milliseconds(pacingMs)
            if elapsed < desired {
                try? await Task.sleep(for: desired - elapsed)
            }
        }
    }

    private func release(key: String) {
        guard var state = queues[key] else { return }
        state.lastCompletedAt = ContinuousClock.now
        if !state.waiters.isEmpty {
            let next = state.waiters.removeFirst()
            queues[key] = state
            next.resume()
        } else {
            state.isRunning = false
            queues[key] = state
        }
    }
}
#endif
