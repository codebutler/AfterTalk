// Reactor.swift
// AfterTalkEmbed
//
// Swift concurrency driven by the embedder: every job (task start, actor hop,
// continuation resume, Task.sleep wake-up) is queued here and runs only when
// the host calls `at_poll()`. The WASI runtime's own cooperative executor
// would instead block in `poll_oneoff` inside an async main and never give the
// host its thread back.
//
// This uses Swift's EXPERIMENTAL custom global executor interface
// (`ExecutorFactory`, `_createExecutors(factory:)`, `SchedulingExecutor`,
// SPI `ExperimentalCustomExecutors` / `ExperimentalScheduling`). Pinned to
// the swift.org Swift 6.4.2 toolchain and its `swift-6.4.2-RELEASE_wasm`
// SDK; the interface may change in any other release, so re-check this file
// whenever the toolchain moves. No supported alternative exists in 6.4.2:
// JavaScriptKit's event-loop executor would tie the module to a JavaScript
// host.

#if os(WASI)
@_spi(ExperimentalCustomExecutors) @_spi(ExperimentalScheduling) import _Concurrency

final class ReactorExecutor: MainExecutor, TaskExecutor, SchedulingExecutor, @unchecked Sendable {
    nonisolated(unsafe) static let shared = ReactorExecutor()

    private var ready: [UnownedJob] = []
    private var timers: [(deadline: ContinuousClock.Instant, job: UnownedJob)] = []

    func enqueue(_ job: consuming ExecutorJob) {
        ready.append(UnownedJob(job))
    }

    // SchedulingExecutor: Task.sleep asks the default executor directly.
    // Both Swift clocks are CLOCK_MONOTONIC on WASI, so every delay is
    // tracked on ContinuousClock.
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

    // RunLoopExecutor: the embedder's loop is the run loop; nothing blocks here.
    func run() throws {}
    func stop() {}

    /// Run ready jobs and due timers until none are left or `budget` jobs
    /// ran. Returns milliseconds until the next timer, 0 if jobs remain
    /// (budget reached), or -1 if nothing is scheduled.
    func poll(budget: Int) -> Int32 {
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

/// Makes `ReactorExecutor` the main and default executor. Installed by
/// `at_open` before the first task exists.
enum ReactorExecutorFactory: ExecutorFactory {
    static var mainExecutor: any MainExecutor { ReactorExecutor.shared }
    static var defaultExecutor: any TaskExecutor { ReactorExecutor.shared }
}
#endif
