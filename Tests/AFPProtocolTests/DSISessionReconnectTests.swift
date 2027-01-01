// DSISessionReconnectTests.swift
// AFPProtocolTests
//
// `AFPClient.connect()` asks for the server's status on one TCP connection, closes it, and logs in
// on a second one. Request IDs restart with each connection, so nothing left over from the first
// connection may touch a request on the second that has the same ID.

import Foundation
import Testing

@testable import AFPProtocol

@Suite struct DSISessionReconnectTests {

    @Test("A send that fails after reconnecting does not fail the new connection's request")
    func lateSendFailureIsIgnored() async throws {
        let transport = ReconnectTransport(holdsFirstSend: true)
        let session = DSISession(frameTransport: transport)

        // Request 1 on the first connection: its send stays blocked across the disconnect.
        try await session.connect()
        let first = Task { try await session.getServerStatus() }
        await transport.waitForHeldSend()
        await session.disconnect()
        await #expect(throws: DSIError.self) { try await first.value }

        // Request 1 on the second connection is waiting for its reply when the old send fails.
        try await session.connect()
        let second = Task { try await session.getServerStatus() }
        await transport.waitForSentRequests(2)
        await transport.failHeldSend()
        try await Task.sleep(for: .milliseconds(50))
        await transport.replyToLastRequest()

        #expect(try await second.value == ReconnectTransport.status)
        await session.disconnect()
    }

    @Test("Reconnecting straight after a reply never reports a false timeout")
    func finishedRequestTimerDoesNotTimeOutNextConnection() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    let session = DSISession(frameTransport: ReconnectTransport(holdsFirstSend: false))
                    for _ in 0..<200 {
                        try await session.connect()
                        #expect(try await session.getServerStatus() == ReconnectTransport.status)
                        await session.disconnect()
                    }
                }
            }
            try await group.waitForAll()
        }
    }
}

/// An in-memory `DSIFrameTransport` that can hold back one send until the test fails it.
private actor ReconnectTransport: DSIFrameTransport {
    static let status = Data([1, 2, 3, 4])

    private let holdsFirstSend: Bool
    private var requests: [Data] = []
    private var heldSend: CheckedContinuation<Void, any Error>?
    private var receiver: CheckedContinuation<Data, any Error>?
    private var inbox: [Data] = []

    init(holdsFirstSend: Bool) { self.holdsFirstSend = holdsFirstSend }

    private var isConnected = false

    func connect() async throws {
        inbox.removeAll()
        isConnected = true
    }

    func disconnect() async {
        isConnected = false
        receiver?.resume(throwing: DSIError.connectionClosed)
        receiver = nil
    }

    func send(_ frame: Data) async throws {
        // Byte 1 of the DSI header is the command; only DSIGetStatus gets a reply here.
        guard frame[frame.startIndex + 1] == DSICommand.getStatus.rawValue else { return }
        requests.append(frame)
        if holdsFirstSend {
            guard requests.count == 1 else { return }
            try await withCheckedThrowingContinuation { heldSend = $0 }
        } else {
            replyToLastRequest()
        }
    }

    func recv() async throws -> Data {
        guard isConnected else { throw DSIError.notConnected }
        if !inbox.isEmpty { return inbox.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    /// Answers the newest request: same command and ID, reply flag set, no error.
    func replyToLastRequest() {
        guard let request = requests.last else { return }
        var reply = Data(request.prefix(16))
        reply[0] = 1
        reply.replaceSubrange(4..<16, with: [0, 0, 0, 0, 0, 0, 0, UInt8(Self.status.count), 0, 0, 0, 0])
        reply.append(Self.status)
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: reply)
        } else {
            inbox.append(reply)
        }
    }

    func failHeldSend() {
        heldSend?.resume(throwing: DSIError.connectionClosed)
        heldSend = nil
    }

    func waitForHeldSend() async {
        while heldSend == nil { await Task.yield() }
    }

    func waitForSentRequests(_ count: Int) async {
        while requests.count < count { await Task.yield() }
    }
}

@Suite("A server that has stopped reading")
struct DSIStoppedServerTests {
    @Test("Its requests do not pile up answers, and closing does not wait for it")
    func stoppedServer() async throws {
        let transport = StoppedTransport()
        let session = DSISession(frameTransport: transport)
        try await session.connect()
        try await session.openSession()
        for id in 0..<2_000 as Range<UInt16> {
            await transport.deliver(id % 2 == 0 ? DSIPacketBuilder.ticklePacket(requestID: id) : Self.attention(id))
        }
        while await !transport.hasReadAll { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await (1...20).contains(transport.heldSends.count))

        await session.disconnect()
        #expect(await transport.heldSends.isEmpty)
    }

    /// DSIAttention request without an attention code.
    private static func attention(_ id: UInt16) -> Data {
        Data([0, 8, UInt8(id >> 8), UInt8(id & 255)] + [UInt8](repeating: 0, count: 12))
    }
}

/// Answers DSIOpenSession, and takes nothing after it until the connection is closed.
private actor StoppedTransport: DSIFrameTransport {
    private(set) var heldSends: [CheckedContinuation<Void, any Error>] = []
    private var inbox: [Data] = []
    private var receiver: CheckedContinuation<Data, any Error>?
    private var isConnected = false

    var hasReadAll: Bool { inbox.isEmpty && receiver != nil }

    func connect() async throws { isConnected = true }

    func disconnect() async {
        isConnected = false
        heldSends.forEach { $0.resume(throwing: DSIError.connectionClosed) }
        heldSends = []
        receiver?.resume(throwing: DSIError.connectionClosed)
        receiver = nil
    }

    func send(_ frame: Data) async throws {
        let header = [UInt8](frame.prefix(4))
        guard header[1] == DSICommand.openSession.rawValue else {
            return try await withCheckedThrowingContinuation { heldSends.append($0) }
        }
        deliver(Data([1, header[1], header[2], header[3]] + [UInt8](repeating: 0, count: 12)))
    }

    func deliver(_ frame: Data) {
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: frame)
        } else {
            inbox.append(frame)
        }
    }

    func recv() async throws -> Data {
        guard isConnected else { throw DSIError.notConnected }
        if !inbox.isEmpty { return inbox.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }
}
