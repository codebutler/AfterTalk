// LobbyStorage.swift
// AfterTalkChat

#if os(WASI)
public import FoundationEssentials
#else
import Dispatch
public import Foundation
#endif

/// Where something of the Lobby stays while the program doesn't run.
public struct LobbyStorage: Sendable {
    let load: @Sendable () -> Data?
    let replace: @Sendable (_ contents: (Data?) throws -> Data) throws -> Void

    /// - Parameter replace: Calls its argument with what is there now, which another program may have
    ///   written, and keeps the answer. No other program may write in between.
    public init(
        load: @escaping @Sendable () -> Data?,
        replace: @escaping @Sendable (_ contents: (Data?) throws -> Data) throws -> Void
    ) {
        self.load = load
        self.replace = replace
    }
}

/// Work with the Lobby's files, away from the threads that Swift shares.
enum LobbyFiles {
    /// Reads or writes files without holding up others, one after the other. Another program can have the
    /// lock for a while.
    static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        #if os(WASI)
        return try body()
        #else
        return try await withCheckedThrowingContinuation { (done: CheckedContinuation<T, any Error>) in
            queue.async { done.resume(with: Result(catching: body)) }
        }
        #endif
    }

    #if !os(WASI)
    private static let queue = DispatchQueue(label: "com.codebutler.aftertalk.lobby.files")
    #endif
}
