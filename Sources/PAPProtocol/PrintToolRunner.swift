// PrintToolRunner.swift
// PAPProtocol
//
// Worker threads and helpers for the host print tools (`gs`, `pstopdf`, `pdftops`, `pdftoppm`,
// `cupsfilter`, `lp`, `lpstat`) shared by the PAP, LPR and AirPrint print paths.
//
// PostScript is a programming language (*PostScript Language Reference Manual*, 2nd Ed., Ch. 3),
// so a received job can loop forever (`{} loop`) or emit pages forever (`{showpage} loop`).
// Every tool therefore runs through `SubprocessRunner`, with a deadline, an output size cap, and
// task cancellation.

#if !os(WASI)

public import Foundation
import Utilities

/// Runs print conversions on worker threads, off Swift's cooperative thread pool.
public enum PrintToolRunner {
    /// Throw `CancellationError` when the task that called ``runBlocking(_:)`` was cancelled.
    /// Long conversions call this between pages.
    public static func checkCancellation() throws {
        if SubprocessRunner.cancellation?.isCancelled == true {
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
        let flag = SubprocessRunner.CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                workers.addOperation {
                    guard !flag.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(with: Result {
                        try SubprocessRunner.$cancellation.withValue(flag) { try body() }
                    })
                }
            }
        } onCancel: {
            flag.cancel()
        }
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
