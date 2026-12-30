// PrintToolRunner.swift
// PAPProtocol
//
// Bounded execution of the host print tools (`gs`, `pstopdf`, `pdftops`, `pdftoppm`,
// `cupsfilter`, `lp`, `lpstat`) shared by the PAP, LPR and AirPrint print paths.
//
// PostScript is a programming language (*PostScript Language Reference Manual*, 2nd Ed., Ch. 3),
// so a received job can loop forever (`{} loop`) or emit pages forever (`{showpage} loop`).
// Every tool therefore runs with a deadline, an output size cap, and task cancellation.

#if !os(WASI)

public import Foundation
import Dispatch

/// Runs host print tools with a deadline, an output cap and cancellation, off Swift's
/// cooperative thread pool.
public enum PrintToolRunner {
    /// Limits applied to one tool invocation.
    public struct Limits: Sendable, Equatable {
        /// Seconds the tool may run before it is terminated.
        public var timeout: TimeInterval
        /// Maximum bytes the tool may write to standard output or below `outputPath`.
        public var maxOutputBytes: Int

        /// Create tool limits (defaults: 2 minutes, 1 GiB).
        public init(timeout: TimeInterval = 120, maxOutputBytes: Int = 1 << 30) {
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

    /// Cancellation flag of the print operation running on the current thread, set by
    /// ``runBlocking(_:)`` and polled by ``run(executablePath:arguments:limits:outputPath:)``.
    @TaskLocal static var cancellation: CancellationFlag?

    /// Throw `CancellationError` when the task that called ``runBlocking(_:)`` was cancelled.
    /// Long conversions call this between pages.
    public static func checkCancellation() throws {
        if cancellation?.isCancelled == true {
            throw CancellationError()
        }
    }

    /// Dedicated worker threads for conversions. The width bounds how many conversions run at
    /// once, so a burst of slow jobs queues instead of starting a process each.
    private static let workers: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.codebutler.aftertalk.print-tools"
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    /// Run blocking print work on a dedicated worker thread, never on Swift's cooperative pool.
    ///
    /// Cancelling the calling task terminates a tool that is running inside `body`, or skips
    /// `body` when it is still queued.
    public static func runBlocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        let flag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                workers.addOperation {
                    guard !flag.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(with: Swift.Result {
                        try $cancellation.withValue(flag) { try body() }
                    })
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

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
    /// from ``runBlocking(_:)`` or another dedicated thread.
    ///
    /// - Parameter outputPath: File or directory the tool writes to, checked against
    ///   ``Limits/maxOutputBytes`` while the tool runs.
    public static func run(
        executablePath: String,
        arguments: [String],
        limits: Limits = Limits(),
        outputPath: String? = nil
    ) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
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

        // Wait for exit in short steps, checking the deadline, cancellation and output size.
        let deadline = Date(timeIntervalSinceNow: limits.timeout)
        var stopReason: StopReason?
        while exited.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            if cancellation?.isCancelled == true {
                stopReason = .cancelled
            } else if Date() >= deadline {
                stopReason = .timedOut
            } else if out.isOverflowed || (outputPath.map { sizeOnDisk($0) > limits.maxOutputBytes } ?? false) {
                stopReason = .outputTooLarge
            }
            guard stopReason != nil else { continue }
            // SIGTERM first, so the tool can remove its own temporary files, then SIGKILL.
            process.terminate()
            if exited.wait(timeout: .now() + .seconds(2)) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + .seconds(2))
            }
            break
        }

        // A helper started by the tool may keep the pipes open after the tool is gone.
        _ = readers.wait(timeout: .now() + .seconds(5))
        if stopReason == nil, out.isOverflowed {
            stopReason = .outputTooLarge
        }
        return Result(
            status: stopReason == nil ? process.terminationStatus : -1,
            stdout: out.contents,
            stderr: err.contents,
            stopReason: stopReason
        )
    }

    /// Size in bytes of the file at `path`, or of the files directly inside it.
    private static func sizeOnDisk(_ path: String) -> Int {
        let manager = FileManager.default
        func fileSize(_ path: String) -> Int {
            ((try? manager.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
        }
        guard let names = try? manager.contentsOfDirectory(atPath: path) else {
            return fileSize(path)
        }
        return names.reduce(0) { $0 + fileSize(path + "/" + $1) }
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

    /// Escape a path for Ghostscript's `-sOutputFile=`, where `%` starts a page-number format
    /// and `%%` is a literal percent sign (Ghostscript *Use*, "One page per file").
    public static func ghostscriptOutputPath(_ path: String) -> String {
        path.replacingOccurrences(of: "%", with: "%%")
    }

    /// Create a new directory readable only by the current user for temporary print files.
    public static func makePrivateTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-print-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }
}

#endif // !os(WASI)
