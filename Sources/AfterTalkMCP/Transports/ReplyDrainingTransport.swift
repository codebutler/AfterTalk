// ReplyDrainingTransport.swift
// AfterTalkMCP
//
// Keeps an MCP server running until it has answered the requests it received before its input ended, and
// takes new requests only as fast as the answers are read.

#if !os(WASI)
public import Foundation
public import Logging
public import MCP
import Utilities

/// Counts JSON-RPC requests that have been passed on and have no reply yet.
///
/// An MCP server cancels its running requests as soon as its input ends. So the end of the input is held
/// back until the replies are in: by ``UnixSocketStdioProxy`` for the desktop app, and by
/// ``ReplyDrainingTransport`` for a server in this process. Messages are newline-delimited JSON-RPC 2.0 objects or batch arrays
/// (Model Context Protocol, "Transports", stdio).
final class OutstandingReplies: Sendable {
    /// Longest wait for outstanding replies after the input ends.
    static let drainSeconds = 30

    private struct State {
        /// The sizes of the requests without a reply, by ID. A client may use an ID twice.
        var pending: [String: [Int]] = [:]
        var requestBytes = Data()
        var replyBytes = Data()
        var inputEnded = false

        mutating func remove(_ id: String) {
            pending[id]?.removeLast()
            if pending[id]?.isEmpty == true { pending[id] = nil }
        }
    }

    private let state = Locked(State())

    /// Notes request bytes on their way to the server.
    /// - Returns: How many requests they held.
    @discardableResult
    func sent(_ bytes: Data) -> Int {
        state.withLock { state in
            var requests = 0
            for message in Self.takeMessages(from: &state.requestBytes, adding: bytes) {
                // `subscriptions/listen` stays open for the whole session and has no reply to wait for.
                if let method = message["method"] as? String, method != "subscriptions/listen",
                   let id = message["id"] {
                    // Requests of a batch share its size.
                    state.pending["\(id)", default: []].append(requests == 0 ? bytes.count : 0)
                    requests += 1
                }
                // A cancelled request gets no reply (Model Context Protocol, "Cancellation").
                if message["method"] as? String == "notifications/cancelled",
                   let id = (message["params"] as? [String: Any])?["requestId"] {
                    state.remove("\(id)")
                }
            }
            return requests
        }
    }

    /// Notes bytes that the server sent. Returns true when input has ended and nothing is outstanding.
    func received(_ bytes: Data) -> Bool {
        state.withLock { state in
            for message in Self.takeMessages(from: &state.replyBytes, adding: bytes) {
                if message["method"] == nil, let id = message["id"] {
                    state.remove("\(id)")
                }
            }
            return state.inputEnded && state.pending.isEmpty
        }
    }

    /// The requests without a reply, and their bytes.
    var outstanding: (count: Int, bytes: Int) {
        state.withLock { state in
            state.pending.values.reduce(into: (0, 0)) { $0.0 += $1.count; $0.1 += $1.reduce(0, +) }
        }
    }

    var hasInputEnded: Bool { state.withLock { $0.inputEnded } }

    /// Notes the end of input. Returns true when nothing is outstanding.
    func endInput() -> Bool {
        state.withLock { state in
            state.inputEnded = true
            return state.pending.isEmpty
        }
    }

    private static func takeMessages(from buffer: inout Data, adding bytes: Data) -> [[String: Any]] {
        buffer.append(bytes)
        guard bytes.contains(0x0A) else { return [] }
        var messages: [[String: Any]] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let json = try? JSONSerialization.jsonObject(with: Data(buffer[buffer.startIndex..<newline]))
            if let object = json as? [String: Any] {
                messages.append(object)
            } else if let batch = json as? [[String: Any]] {
                messages += batch
            }
            buffer = Data(buffer[buffer.index(after: newline)...])
        }
        return messages
    }
}

/// Passes messages between an MCP server and `base`, and holds back the end of the input until every
/// request has its reply, for up to ``OutstandingReplies/drainSeconds``.
///
/// `printf '...' | aft mcp` ends the input right after the last request, while a tool may still be
/// connecting. The SDK cancels running requests at that point, so the reply would be lost although the
/// tool may already have acted.
///
/// It also holds back further messages while too many requests or replies are in memory. The SDK reads
/// on whatever happens to its replies, so a client that sends requests and reads no replies would
/// otherwise fill the memory. ``base`` must hand out a message only when it is asked for one.
public actor ReplyDrainingTransport: Transport {
    public nonisolated let logger: Logger

    /// Most requests without a reply, and most messages on their way out.
    static let maximumMessages = 32
    /// Most bytes of each of them.
    static let maximumBytes = 8 * 1024 * 1024

    private let base: any Transport
    private let replies = OutstandingReplies()
    private var input: AsyncThrowingStream<Data, any Error>.AsyncIterator?
    /// Messages that ``send(_:options:)`` has not handed over yet, and their bytes. A reply to a cancelled request
    /// counts only here.
    private var sending = (count: 0, bytes: 0)
    /// Whether nothing more is passed on.
    private var isFinished = false
    /// The ``nextMessage()`` that waits for a reply to be sent. There is only one.
    private var waiter: CheckedContinuation<Void, Never>?

    public init(_ base: any Transport, logger: Logger = Logger(label: "com.codebutler.aftertalk.mcp.drain")) {
        self.base = base
        self.logger = logger
    }

    public func connect() async throws {
        try await base.connect()
        input = await base.receive().makeAsyncIterator()
    }

    public func disconnect() async {
        finish()
        await base.disconnect()
    }

    public func send(_ data: Data, options: TransportSendOptions) async throws {
        sending = (sending.count + 1, sending.bytes + data.count)
        defer {
            sending = (sending.count - 1, sending.bytes - data.count)
            wake()
        }
        do {
            try await base.send(data, options: options)
        } catch {
            _ = replies.received(data + [0x0A])
            // Nobody reads the replies any more.
            if replies.hasInputEnded { finish() }
            throw error
        }
        _ = replies.received(data + [0x0A])
    }

    public func receive() async -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { try await self.nextMessage() }
    }

    /// The next message for the server, or nil at the end.
    private func nextMessage() async throws -> Data? {
        while !isFinished, isFull { await waitForReply() }
        guard !isFinished, var iterator = input else { return nil }
        guard let message = try await iterator.next(isolation: self) else {
            await drain()
            return nil
        }
        input = iterator
        // Messages come without the newline that separates them on the wire.
        guard replies.sent(message + [0x0A]) <= Self.maximumMessages else {
            throw AfterTalkMCPError.operationFailed("A batch may hold at most \(Self.maximumMessages) requests.")
        }
        return message
    }

    private var isFull: Bool {
        let outstanding = replies.outstanding
        return max(outstanding.count, sending.count) >= Self.maximumMessages
            || max(outstanding.bytes, sending.bytes) >= Self.maximumBytes
    }

    /// Waits after the end of the input until the replies are in.
    private func drain() async {
        guard !replies.endInput() else { return }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(OutstandingReplies.drainSeconds))
            finish()
        }
        while !isFinished, replies.outstanding.count > 0 { await waitForReply() }
        deadline.cancel()
    }

    private func waitForReply() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { isFinished = true }
                if isFinished { continuation.resume() } else { waiter = continuation }
            }
        } onCancel: {
            Task { await self.finish() }
        }
    }

    private func finish() {
        isFinished = true
        wake()
    }

    private func wake() {
        waiter?.resume()
        waiter = nil
    }
}
#endif
