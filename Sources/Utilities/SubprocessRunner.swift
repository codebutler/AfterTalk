// SubprocessRunner.swift
// Utilities
//
// Runs a host program to completion with a deadline, an output size cap, and cancellation.
//
// Both output pipes are read while the program runs. A program that writes more than a pipe holds
// (64 KB on Linux and macOS) while nobody reads it blocks forever, and so does whoever waits for it.
// Children that stream for as long as a feature is on (screen and audio capture, mDNS
// advertisers) do not fit here and manage their own process.

#if !os(WASI)

public import Foundation
import Dispatch
#if canImport(Glibc)
import Glibc
#endif

/// Runs host programs with a deadline, an output cap and cancellation.
public enum SubprocessRunner {
    /// Limits applied to one tool invocation.
    public struct Limits: Sendable, Equatable {
        /// Seconds the tool may run before it is terminated, or nil for a tool that waits for the user.
        public var timeout: TimeInterval?
        /// Maximum bytes the tool may write to standard output or below `outputPath`.
        public var maxOutputBytes: Int

        /// Create tool limits (defaults: 2 minutes, 1 GiB).
        public init(timeout: TimeInterval? = 120, maxOutputBytes: Int = 1 << 30) {
            self.timeout = timeout
            self.maxOutputBytes = maxOutputBytes
        }
    }

    /// Why a tool was stopped before it finished by itself.
    public enum StopReason: Sendable, Equatable {
        /// The deadline in ``Limits/timeout`` passed.
        case timedOut
        /// The output exceeded ``Limits/maxOutputBytes``.
        case outputTooLarge
        /// The surrounding task was cancelled.
        case cancelled
    }

    /// Outcome of one tool invocation.
    public struct Result: Sendable {
        /// Process exit status, or `-1` when it could not be started or was stopped.
        public let status: Int32
        /// Captured standard output.
        public let stdout: Data
        /// Captured standard error, or the launch error text.
        public let stderr: Data
        /// Set when the runner stopped the tool.
        public let stopReason: StopReason?

        /// True when the tool ran to completion with exit status 0.
        public var succeeded: Bool { status == 0 && stopReason == nil }
    }

    /// Thread-safe one-way cancellation flag shared between a task and its worker thread.
    public final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        /// Create an unset flag.
        public init() {}

        /// Whether ``cancel()`` was called.
        public var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        /// Request cancellation.
        public func cancel() {
            lock.withLock { cancelled = true }
        }
    }

    /// Cancellation flag that ``run(executablePath:arguments:limits:outputPath:)`` polls on the
    /// current thread. Set it around blocking work to be able to stop a tool inside that work.
    @TaskLocal public static var cancellation: CancellationFlag?

    /// Collects one pipe without exceeding a byte limit.
    private final class PipeCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var overflowed = false
        private let limit: Int

        init(limit: Int) {
            self.limit = limit
        }

        /// Bytes collected so far.
        var contents: Data { lock.withLock { data } }
        /// True once the tool produced more than `limit` bytes.
        var isOverflowed: Bool { lock.withLock { overflowed } }

        /// Read `handle` to EOF. Bytes past the limit are discarded, so the tool never blocks
        /// on a full pipe while the runner is terminating it.
        func drain(_ handle: FileHandle) {
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { return }
                lock.withLock {
                    if data.count + chunk.count <= limit {
                        data.append(chunk)
                    } else {
                        overflowed = true
                    }
                }
            }
        }
    }

    /// Run `executablePath` to completion within `limits`. Blocks the calling thread, so call it
    /// from a dedicated thread or queue, or use ``runAsync(executablePath:arguments:limits:outputPath:)``.
    ///
    /// - Parameter outputPath: File or directory the tool writes to, checked against
    ///   ``Limits/maxOutputBytes`` while the tool runs.
    /// - Parameter scratchPath: Directory of the tool's temporary files, which count as output too.
    /// - Parameter environment: Variables to set for the tool in addition to this program's own.
    public static func run(
        executablePath: String,
        arguments: [String],
        limits: Limits = Limits(),
        outputPath: String? = nil,
        scratchPath: String? = nil,
        environment: [String: String] = [:]
    ) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        do {
            try process.run()
        } catch {
            return Result(status: -1, stdout: Data(), stderr: Data(error.localizedDescription.utf8), stopReason: nil)
        }

        // Drain both pipes concurrently so a verbose tool never blocks on a full pipe buffer.
        let out = PipeCollector(limit: limits.maxOutputBytes)
        let err = PipeCollector(limit: 1 << 20)
        let readers = DispatchGroup()
        for (collector, pipe) in [(out, outPipe), (err, errPipe)] {
            let handle = pipe.fileHandleForReading
            readers.enter()
            Thread.detachNewThread {
                collector.drain(handle)
                readers.leave()
            }
        }

        /// Wait up to `seconds` for the exit, and return the status, or nil if the tool still runs.
        func waitForExit(seconds: TimeInterval) -> Int32? {
            let end = Date(timeIntervalSinceNow: seconds)
            repeat {
                if exited.wait(timeout: .now() + .milliseconds(100)) == .success { return process.terminationStatus }
                #if canImport(Glibc)
                if let status = exitStatus(of: process.processIdentifier) { return status }
                #endif
            } while Date() < end
            return nil
        }

        // Wait for exit in short steps, checking the deadline, cancellation and output size.
        let deadline = limits.timeout.map { Date(timeIntervalSinceNow: $0) } ?? .distantFuture
        var stopReason: StopReason?
        var status = waitForExit(seconds: 0)
        while status == nil, stopReason == nil {
            if cancellation?.isCancelled == true {
                stopReason = .cancelled
            } else if Date() >= deadline {
                stopReason = .timedOut
            } else if out.isOverflowed || outputSize(of: [outputPath, scratchPath].compactMap { $0 }, limit: limits.maxOutputBytes) > limits.maxOutputBytes {
                stopReason = .outputTooLarge
            } else {
                status = waitForExit(seconds: 0)
            }
        }
        if stopReason != nil {
            // SIGTERM first, so the tool can remove its own temporary files, then SIGKILL.
            process.terminate()
            if waitForExit(seconds: 2) == nil {
                kill(process.processIdentifier, SIGKILL)
                _ = waitForExit(seconds: 2)
            }
        }

        // A helper started by the tool may keep the pipes open after the tool is gone.
        _ = readers.wait(timeout: .now() + .seconds(5))
        if stopReason == nil, out.isOverflowed {
            stopReason = .outputTooLarge
        }
        return Result(
            status: stopReason == nil ? status ?? -1 : -1,
            stdout: out.contents,
            stderr: err.contents,
            stopReason: stopReason
        )
    }

    /// Run `executablePath` without blocking the caller. Cancelling the calling task stops the tool.
    public static func runAsync(
        executablePath: String,
        arguments: [String],
        limits: Limits = Limits(),
        outputPath: String? = nil
    ) async -> Result {
        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: $cancellation.withValue(flag) {
                        run(executablePath: executablePath, arguments: arguments, limits: limits, outputPath: outputPath)
                    })
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    #if canImport(Glibc)
    /// Exit status of a child, or nil while it runs. Leaves the child for Foundation to reap.
    ///
    /// Foundation on Linux learns of an exit when a socket that the child inherited closes. A
    /// grandchild, or another child started at the same moment, can hold that socket open long
    /// after the exit.
    private static func exitStatus(of pid: pid_t) -> Int32? {
        var info = unsafe siginfo_t()
        guard unsafe waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0,
              unsafe info.si_signo == SIGCHLD else { return nil }
        return unsafe info._sifields._sigchld.si_status
    }
    #endif

    /// Total size in bytes of `paths`, as ``sizeOnDisk(_:limit:)`` counts them. Stops adding once
    /// the total passes `limit`.
    ///
    /// The sizes come from files that the tool writes, which may process an untrusted document
    /// (Ghostscript running a print job). A sparse file can report a size near `Int.max` while using
    /// no disk, so the sum saturates at `Int.max` instead of trapping.
    private static func outputSize(of paths: [String], limit: Int) -> Int {
        var total = 0
        for path in paths where total <= limit {
            total = total.saturatingAdd(sizeOnDisk(path, limit: limit))
        }
        return total
    }

    /// Size in bytes of the file at `path`, or of the files directly inside it. Saturates at
    /// `Int.max` and stops reading the directory once the total passes `limit`.
    private static func sizeOnDisk(_ path: String, limit: Int) -> Int {
        let manager = FileManager.default
        func fileSize(_ path: String) -> Int {
            // Reported (logical) size, so a sparse file counts at its full size and cannot slip past
            // the cap. Sizes that do not fit in `Int` count as `Int.max`.
            guard let size = (try? manager.attributesOfItem(atPath: path))?[.size] as? NSNumber else { return 0 }
            return Int(exactly: size.uint64Value) ?? .max
        }
        guard let names = try? manager.contentsOfDirectory(atPath: path) else {
            return fileSize(path)
        }
        var total = 0
        for name in names where total <= limit {
            total = total.saturatingAdd(fileSize(path + "/" + name))
        }
        return total
    }

    /// Resolve an executable name by searching `PATH`, then the standard Unix and Homebrew directories.
    public static func findExecutable(_ name: String) -> String? {
        let pathDirectories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let standardDirectories = ["/usr/bin", "/usr/sbin", "/usr/local/bin", "/opt/homebrew/bin", "/bin"]
        for directory in pathDirectories + standardDirectories {
            let candidate = "\(directory)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

#endif // !os(WASI)
