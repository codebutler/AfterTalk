// AsyncCleanup.swift
// Utilities
//
// `defer` for cleanup that has to be awaited.

/// Runs `body`, then `cleanup`, also when `body` throws, and returns only once both are done.
///
/// A task started in a `defer` block may not run any more when a command-line program ends, which leaves
/// the peer with an open connection. `defer { await … }` needs Swift 6.4 (SE-0493), and the macOS builds
/// use an older compiler.
public func withCleanup<Result>(
    _ cleanup: () async -> Void,
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> Result
) async rethrows -> Result {
    let result: Result
    do {
        result = try await body()
    } catch {
        await cleanup()
        throw error
    }
    await cleanup()
    return result
}
