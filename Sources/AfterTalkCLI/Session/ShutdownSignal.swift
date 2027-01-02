// ShutdownSignal.swift
// AfterTalkCLI
//
// Lets a server command clean up when Ctrl+C or a service manager stops it.

import Dispatch
import Foundation

/// Catches SIGINT (Ctrl+C) and SIGTERM (`kill`, systemd, launchd) from the moment it is created.
///
/// `@unchecked` because dispatch sources are thread-safe, but not marked so on Linux.
///
/// Create it before the server starts, so that a signal during the start also leads to a clean
/// shutdown, and `wait()` once the server runs.
///
/// `@unchecked`: both properties are set once. Dispatch sources are not marked Sendable on Linux, though they are
/// thread-safe.
final class ShutdownSignal: @unchecked Sendable {
    private let signals: AsyncStream<Void>
    private let sources: [any DispatchSourceSignal]

    /// - Parameter endsOnSecondSignal: Whether a second signal ends the process at once, so that a start or
    ///   shutdown that hangs can still be stopped. Otherwise every signal after the first is ignored.
    init(endsOnSecondSignal: Bool = true) {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        signals = stream
        sources = [SIGINT, SIGTERM].map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                if endsOnSecondSignal {
                    signal(SIGINT, SIG_DFL)
                    signal(SIGTERM, SIG_DFL)
                }
                continuation.finish()
            }
            // A dispatch source only observes a signal. Unless it is ignored, the default action
            // still ends the process.
            signal(number, SIG_IGN)
            source.resume()
            return source
        }
    }

    deinit {
        for source in sources { source.cancel() }
    }

    /// Returns after the first signal, at once if it has already come.
    func wait() async {
        for await _ in signals {}
    }
}
