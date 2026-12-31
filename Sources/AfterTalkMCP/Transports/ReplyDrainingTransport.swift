// ReplyDrainingTransport.swift
// AfterTalkMCP
//
// Keeps an MCP server running until it has answered the requests it received before its input ended.

#if !os(WASI)
public import Foundation
public import Logging
public import MCP

/// Counts JSON-RPC requests that have been passed on and have no reply yet.
///
/// An MCP server cancels its running requests as soon as its input ends. So the end of the input is held
/// back until the replies are in: by ``UnixSocketStdioProxy`` for the desktop app, and by
/// ``ReplyDrainingTransport`` for a server in this process. Messages are newline-delimited JSON-RPC 2.0 objects or batch arrays
/// (Model Context Protocol, "Transports", stdio).
final class OutstandingReplies: @unchecked Sendable {
    /// Longest wait for outstanding replies after the input ends.
    static let drainSeconds = 30

    private let lock = NSLock()
    private var pending: Set<String> = []
    private var requestBytes = Data()
    private var replyBytes = Data()
    private var inputEnded = false

    /// Notes request bytes on their way to the server.
    func sent(_ bytes: Data) {
        lock.withLock {
            for message in Self.takeMessages(from: &requestBytes, adding: bytes) {
                // `subscriptions/listen` stays open for the whole session and has no reply to wait for.
                if let method = message["method"] as? String, method != "subscriptions/listen",
                   let id = message["id"] {
                    pending.insert("\(id)")
                }
                // A cancelled request gets no reply (Model Context Protocol, "Cancellation").
                if message["method"] as? String == "notifications/cancelled",
                   let id = (message["params"] as? [String: Any])?["requestId"] {
                    pending.remove("\(id)")
                }
            }
        }
    }

    /// Notes bytes that the server sent. Returns true when input has ended and nothing is outstanding.
    func received(_ bytes: Data) -> Bool {
        lock.withLock {
            for message in Self.takeMessages(from: &replyBytes, adding: bytes) {
                if message["method"] == nil, let id = message["id"] {
                    pending.remove("\(id)")
                }
            }
            return inputEnded && pending.isEmpty
        }
    }

    var hasInputEnded: Bool { lock.withLock { inputEnded } }

    /// Notes the end of input. Returns true when nothing is outstanding.
    func endInput() -> Bool {
        lock.withLock {
            inputEnded = true
            return pending.isEmpty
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
public actor ReplyDrainingTransport: Transport {
    public nonisolated let logger: Logger

    private let base: any Transport
    private let replies = OutstandingReplies()
    private let messages: AsyncThrowingStream<Data, any Error>
    private let messagesContinuation: AsyncThrowingStream<Data, any Error>.Continuation
    private var pump: Task<Void, Never>?
    private var deadline: Task<Void, Never>?

    public init(_ base: any Transport, logger: Logger = Logger(label: "com.codebutler.aftertalk.mcp.drain")) {
        self.base = base
        self.logger = logger
        (messages, messagesContinuation) = AsyncThrowingStream.makeStream()
    }

    public func connect() async throws {
        try await base.connect()
        let input = await base.receive()
        pump = Task {
            do {
                for try await message in input {
                    // Messages come without the newline that separates them on the wire.
                    replies.sent(message + [0x0A])
                    messagesContinuation.yield(message)
                }
                inputEnded()
            } catch {
                messagesContinuation.finish(throwing: error)
            }
        }
    }

    public func disconnect() async {
        pump?.cancel()
        deadline?.cancel()
        messagesContinuation.finish()
        await base.disconnect()
    }

    public func send(_ data: Data, options: TransportSendOptions) async throws {
        do {
            try await base.send(data, options: options)
        } catch {
            // Nobody reads the replies any more.
            if replies.hasInputEnded { messagesContinuation.finish() }
            throw error
        }
        if replies.received(data + [0x0A]) { messagesContinuation.finish() }
    }

    public func receive() async -> AsyncThrowingStream<Data, any Error> {
        messages
    }

    private func inputEnded() {
        guard !replies.endInput() else {
            messagesContinuation.finish()
            return
        }
        deadline = Task {
            try? await Task.sleep(for: .seconds(OutstandingReplies.drainSeconds))
            messagesContinuation.finish()
        }
    }
}
#endif
