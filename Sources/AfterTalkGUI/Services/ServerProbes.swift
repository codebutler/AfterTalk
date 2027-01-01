/// Limits how many servers are asked for their details at the same time.
///
/// Who answers a search on the local network decides how many servers it names. Asking them all at once
/// could use up the files and connections that the app may have open.
@MainActor
final class ServerProbes {
    static let shared = ServerProbes()
    static let maxRunning = 8

    private(set) var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Runs `probe` when it is its turn, or returns nil if the task was cancelled before that.
    func run<T: Sendable>(_ probe: @Sendable () async -> T?) async -> T? {
        if running < Self.maxRunning {
            running += 1
        } else {
            // The one that ends hands over its place.
            await withCheckedContinuation { waiting.append($0) }
        }
        defer {
            if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
        }
        return Task.isCancelled ? nil : await probe()
    }
}
