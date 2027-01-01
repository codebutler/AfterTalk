import Foundation

/// Sends the mouse and keyboard input of one remote screen window to the Mac, one event after the other.
///
/// The window produces events faster than the network takes them, and some at the same moment, such as a key's
/// down and up. A task for each event would let them overtake each other: a key that goes up before it goes down
/// stays held on the Mac, and a click can land where the pointer was before. Both Network Assistant's `0x20`
/// events and Timbuktu's input messages are played back in the order in which they arrive.
final class RemoteInputQueue: Sendable {
    private let events: AsyncStream<@Sendable () async -> Void>.Continuation
    private let sender: Task<Void, Never>

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: (@Sendable () async -> Void).self)
        events = continuation
        sender = Task.detached {
            for await send in stream {
                guard !Task.isCancelled else { return }
                await send()
            }
        }
    }

    /// Adds `send` behind everything that was added before, and returns at once.
    func add(_ send: @escaping @Sendable () async -> Void) {
        events.yield(send)
    }

    deinit {
        events.finish()
    }
}
