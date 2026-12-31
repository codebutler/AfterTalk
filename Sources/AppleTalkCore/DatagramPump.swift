// DatagramPump.swift
// AppleTalkCore
//
// Turns a read that waits as long as it takes into one that gives up.

/// Receives datagrams from a source whose read can't be broken off, such as the macOS helper, and keeps
/// them for `readDDP()`.
///
/// On a quiet cable such a read may never return. A client that looks for a router there would wait for
/// ever, although *Inside AppleTalk, 2nd Ed.*, Ch. 8 p. 8-9 lets it go on without one. The pump leaves the
/// read waiting in a task of its own, one at a time, and its own ``next()`` returns after a short wait, like
/// `readDDP()` of the other transports.
public final class DatagramPump: Sendable {
    private let queue: DatagramQueue
    private let task: Task<Void, Never>

    /// Starts to receive. `receive` is called again until it throws, so it has to fail once its
    /// connection is closed.
    public init(receive: @escaping @Sendable () async throws -> AppleTalkDatagram) {
        let queue = DatagramQueue(capacity: DatagramQueue.serviceCapacity)
        self.queue = queue
        task = Task {
            while !Task.isCancelled, let datagram = try? await receive() {
                queue.push(datagram)
            }
            queue.close(keepingQueued: true)
        }
    }

    deinit { stop() }

    /// The next datagram, or `nil` if none arrives soon. Throws `deviceClosed` once `receive` has failed.
    public func next() async throws -> AppleTalkDatagram? {
        if let datagram = await queue.popForService() { return datagram }
        if queue.isClosed { throw AppleTalkIOError.deviceClosed }
        return nil
    }

    /// Drops what is left. A `receive` that is still waiting ends when its connection is closed.
    public func stop() {
        task.cancel()
        queue.close()
    }
}
