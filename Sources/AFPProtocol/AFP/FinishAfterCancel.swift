// FinishAfterCancel.swift
// AFPProtocol

/// Runs a request to its end also when the calling task is cancelled, for what has to be tidied up on the server. After
/// Cancel the caller waits only a moment longer: a server that has stopped answering would keep it for the whole time
/// limit of each request.
///
/// - Parameters:
///   - seconds: The longest that the caller waits after Cancel. Then this throws `CancellationError`, and the request goes
///     on by itself.
///   - late: Gets the result of a request that ended after that, such as a fork that must be closed again.
public func finishAfterCancel<Result: Sendable>(
    within seconds: UInt64 = 3,
    _ request: @escaping @Sendable () async throws -> Result,
    late: @escaping @Sendable (Result) async -> Void = { _ in }
) async throws -> Result {
    let (results, continuation) = AsyncStream.makeStream(of: Swift.Result<Result, any Error>.self)
    Task {
        let result: Swift.Result<Result, any Error>
        do { result = .success(try await request()) } catch { result = .failure(error) }
        // `terminated` says that nobody waits any more.
        if case .terminated = continuation.yield(result), case .success(let value) = result { await late(value) }
        continuation.finish()
    }
    let result = await withTaskCancellationHandler {
        // In a task of its own, because waiting for a stream ends at once in a cancelled one.
        await Task {
            for await result in results { return result }
            return .failure(CancellationError())
        }.value
    } onCancel: {
        Task {
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            continuation.finish()
        }
    }
    return try result.get()
}
