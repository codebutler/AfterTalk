// StubSession.swift
// TestSupport

public import AFPServer
public import Foundation

/// A client connection to an AFP server's session handler, without a network.
///
/// Queue the client's commands with `enqueue`, let the handler run them, then read `responses`.
/// Once the queue is empty, `receiveCommand` throws as it does when a client disconnects.
public actor StubSession: AFPServerSession {
    public nonisolated let sessionID: UInt8 = 1
    public nonisolated let clientDescription: String
    public nonisolated let sessionOrigin: AFPSessionOrigin
    public nonisolated let supportsAFP3: Bool
    public nonisolated let transportKind: AFPTransportKind
    public nonisolated let maxReplyQuantum: Int

    private var queue: [AFPIncomingCommand] = []
    public private(set) var responses: [AFPServerResponse] = []
    /// How long the client said it sleeps, `nil` while it is awake.
    public private(set) var sleepMode: Duration?

    /// - Parameters:
    ///   - supportsAFP3: True for a TCP client, false for a client on AppleTalk, which is limited
    ///     to AFP 2.x.
    ///   - maxReplyQuantum: The largest reply. By default what the transport allows: 128 KB on
    ///     TCP, or eight ATP packets on AppleTalk (Inside AppleTalk, 2nd Ed., Ch. 9).
    public init(
        clientDescription: String = "test client",
        origin: AFPSessionOrigin = .localLAN,
        supportsAFP3: Bool = true,
        maxReplyQuantum: Int? = nil
    ) {
        self.clientDescription = clientDescription
        self.sessionOrigin = origin
        self.supportsAFP3 = supportsAFP3
        self.transportKind = supportsAFP3 ? .tcp : .etherTalk
        self.maxReplyQuantum = maxReplyQuantum ?? (supportsAFP3 ? 131_072 : 4_624)
    }

    public func enqueue(_ payload: Data, writeData: Data? = nil) {
        queue.append(AFPIncomingCommand(commandCode: payload[payload.startIndex], payload: payload, writeData: writeData))
    }

    public func receiveCommand() async throws -> AFPIncomingCommand {
        guard !queue.isEmpty else { throw CancellationError() }
        return queue.removeFirst()
    }

    public func sendResponse(_ response: AFPServerResponse) async throws {
        responses.append(response)
    }

    public func requestWriteData(bufferSize: Int) async throws -> Data { Data() }
    public func sendAttention(_ flags: UInt16) async throws {}
    public func setSleepMode(duration: Duration?) { sleepMode = duration }
    public func close() async {}
}
