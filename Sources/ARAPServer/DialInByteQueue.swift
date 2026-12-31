// DialInByteQueue.swift
// ARAPServer
//
// Pure-Swift, WASI-safe bounded queues between a dial-in byte stream, its session and
// the packet forwarders. ARAP (`OTLib$AR2` LPDUs) and PPP (RFC 1662 frames) run over a
// reliable byte stream once TCP carries them, so received bytes must never be dropped:
// they are held back instead. DDP and IPv4 packets are best effort and may be dropped.

import Foundation
import AppleTalkCore
import Utilities

/// Ordered queue of received byte chunks with a high-water mark, for one reader.
final class DialInByteQueue: @unchecked Sendable {
    private let lock = PlatformLock()
    private let highWaterBytes: Int
    /// Called after a refused ``offer(_:)`` once the reader has drained half of the queue.
    private let onDrained: @Sendable () -> Void

    private var chunks: [Data] = []
    private var queuedBytes = 0
    private var isFinished = false
    /// True after ``offer(_:)`` asked the producer to pause.
    private var isPaused = false
    private var reader: CheckedContinuation<Data?, Never>?
    private var blockedSenders: [CheckedContinuation<Void, Never>] = []

    /// Create an empty queue.
    init(highWaterBytes: Int = 65_536, onDrained: @escaping @Sendable () -> Void = {}) {
        self.highWaterBytes = highWaterBytes
        self.onDrained = onDrained
    }

    /// Append `data`. Returns `false` when the producer should pause until `onDrained`; the
    /// data is queued in either case.
    func offer(_ data: Data) -> Bool {
        var waitingReader: CheckedContinuation<Data?, Never>?
        let accepted: Bool = lock.withLock {
            guard !isFinished, !data.isEmpty else { return true }
            if let reader {
                waitingReader = reader
                self.reader = nil
                return true
            }
            chunks.append(data)
            queuedBytes += data.count
            if queuedBytes > highWaterBytes {
                isPaused = true
            }
            return !isPaused
        }
        waitingReader?.resume(returning: data)
        return accepted
    }

    /// Append `data`, then wait while the queue is above its high-water mark.
    func send(_ data: Data) async {
        _ = offer(data)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let mustWait = lock.withLock {
                guard !isFinished, queuedBytes > highWaterBytes else { return false }
                blockedSenders.append(continuation)
                return true
            }
            if !mustWait {
                continuation.resume()
            }
        }
    }

    /// End the stream after the chunks that are already queued.
    func finish() {
        let (waitingReader, senders) = lock.withLock {
            isFinished = true
            let result = (reader, blockedSenders)
            reader = nil
            blockedSenders = []
            return result
        }
        waitingReader?.resume(returning: nil)
        for sender in senders {
            sender.resume()
        }
    }

    /// The queued chunks as an `AsyncStream` that takes one chunk at a time.
    func stream() -> AsyncStream<Data> {
        AsyncStream(unfolding: { [self] in await next() }, onCancel: { [self] in finish() })
    }

    /// Remove the oldest chunk, waiting for one if needed. Returns `nil` at the end.
    private func next() async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            var result: Data?
            var isReady = false
            var senders: [CheckedContinuation<Void, Never>] = []
            var notifyDrained = false
            lock.withLock {
                if chunks.isEmpty {
                    if isFinished {
                        isReady = true
                    } else {
                        reader = continuation
                    }
                    return
                }
                let chunk = chunks.removeFirst()
                queuedBytes -= chunk.count
                result = chunk
                isReady = true
                if queuedBytes <= highWaterBytes / 2 {
                    senders = blockedSenders
                    blockedSenders = []
                    notifyDrained = isPaused
                    isPaused = false
                }
            }
            if isReady {
                continuation.resume(returning: result)
            }
            for sender in senders {
                sender.resume()
            }
            if notifyDrained {
                onDrained()
            }
        }
    }
}

/// Delivers packets to one dial-in client in order, without making the sender wait.
///
/// A client whose link has stalled must not delay the others, so packets beyond the queue
/// capacity are dropped, which both DDP (*Inside AppleTalk* Ch. 4) and IPv4 (RFC 791) allow.
final class DialInPacketQueue<Packet: Sendable>: Sendable {
    private let continuation: AsyncStream<Packet>.Continuation
    private let task: Task<Void, Never>

    /// Create a queue that passes packets to `deliver` one at a time.
    init(capacity: Int, deliver: @escaping @Sendable (Packet) async -> Void) {
        let (stream, continuation) = AsyncStream.makeStream(
            of: Packet.self,
            bufferingPolicy: .bufferingOldest(capacity)
        )
        self.continuation = continuation
        self.task = Task {
            for await packet in stream {
                await deliver(packet)
            }
        }
    }

    deinit {
        stop()
    }

    /// Queue `packet`, or drop it when the client is too far behind.
    func send(_ packet: Packet) {
        continuation.yield(packet)
    }

    /// Discard queued packets and end delivery.
    func stop() {
        continuation.finish()
        task.cancel()
    }
}

extension SerialByteStream {
    /// Write a last message, then close. The stream is closed after one second even when the
    /// peer has stopped reading, so ending a session never waits for the peer.
    func close(afterWriting data: Data) async {
        if !data.isEmpty {
            let deadline = Task {
                guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
                await close()
            }
            try? await write(data)
            deadline.cancel()
        }
        await close()
    }
}
