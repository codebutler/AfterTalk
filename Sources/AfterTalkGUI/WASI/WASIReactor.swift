// WASIReactor.swift
// AfterTalkGUI
//
// Custom Swift concurrency global executor for `wasm32-unknown-wasip1` reactor mode.
// Every Swift `Task`, actor hop, continuation resume, and `Task.sleep` timer is queued
// here and drained cooperatively by the browser's `requestAnimationFrame` loop via
// `wasi_gui_poll()` without ever blocking the main browser thread in `poll_oneoff`.

#if os(WASI)
@_spi(ExperimentalCustomExecutors) @_spi(ExperimentalScheduling) import _Concurrency

final class WASIReactorExecutor: MainExecutor, TaskExecutor, SchedulingExecutor, @unchecked Sendable {
    static let shared = WASIReactorExecutor()

    private var ready: [UnownedJob] = []
    private var timers: [(deadline: ContinuousClock.Instant, job: UnownedJob)] = []

    func enqueue(_ job: consuming ExecutorJob) {
        ready.append(UnownedJob(job))
    }

    func enqueue<C: Clock>(
        _ job: consuming ExecutorJob, after delay: C.Duration, tolerance: C.Duration?, clock: C
    ) {
        let duration = (delay as? Duration) ?? .zero
        timers.append((ContinuousClock.now + max(.zero, duration), UnownedJob(job)))
    }

    func enqueue<C: Clock>(
        _ job: consuming ExecutorJob, at instant: C.Instant, tolerance: C.Duration?, clock: C
    ) {
        enqueue(job, after: clock.now.duration(to: instant), tolerance: tolerance, clock: clock)
    }

    func run() throws {}
    func stop() {}

    /// Runs ready jobs and due timers up to `budget`.
    /// Returns milliseconds until the next scheduled timer, `0` if more work is ready,
    /// or `-1` if idle.
    func poll(budget: Int = 4_000) -> Int32 {
        var ran = 0
        while true {
            let now = ContinuousClock.now
            if timers.contains(where: { $0.deadline <= now }) {
                let due = timers.filter { $0.deadline <= now }.sorted { $0.deadline < $1.deadline }
                timers.removeAll { $0.deadline <= now }
                ready.append(contentsOf: due.map(\.job))
            }
            if ready.isEmpty { break }
            let batch = ready
            ready = []
            for (index, job) in batch.enumerated() {
                job.runSynchronously(on: asUnownedSerialExecutor())
                ran += 1
                if ran >= budget {
                    ready.insert(contentsOf: batch[(index + 1)...], at: 0)
                    return 0
                }
            }
        }
        guard let next = timers.map(\.deadline).min() else { return -1 }
        let wait = ContinuousClock.now.duration(to: next)
        guard wait > .zero else { return 0 }
        let (seconds, attoseconds) = wait.components
        let milliseconds = seconds * 1000 + (attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
        return Int32(clamping: milliseconds)
    }
}

enum WASIReactorExecutorFactory: ExecutorFactory {
    static var mainExecutor: any MainExecutor { WASIReactorExecutor.shared }
    static var defaultExecutor: any TaskExecutor { WASIReactorExecutor.shared }
}
#endif
