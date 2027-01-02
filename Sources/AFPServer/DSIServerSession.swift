// DSIServerSession.swift
// AFPServer
//
// An AFP session over TCP.

#if !os(WASI)
import Foundation
import NIOCore
import AFPProtocol
import AppleTalkCore
import Logging
import Utilities

/// Server end of one AFP over TCP (DSI) session.
actor DSIServerSessionImpl: AFPServerSession {
    public nonisolated let sessionID: UInt8
    public nonisolated let clientDescription: String
    /// Remote client IP address (without ephemeral TCP port) used to bucket `LoginThrottle`
    /// independently per TCP client instead of collapsing all TCP clients onto key `0`.
    public nonisolated let clientIPAddress: String

    private let channel: any Channel
    private weak var server: DSIServer?

    /// A request that waits for its turn.
    private struct QueuedRequest {
        let dsiCommand: DSICommand
        let requestID: UInt16
        let command: AFPIncomingCommand
        /// Runs on the event loop once the reply is written.
        let answered: @Sendable () -> Void
    }

    private var pending: [QueuedRequest] = []
    private var currentRequest: QueuedRequest?
    private var commandWaiter: CheckedContinuation<AFPIncomingCommand, any Error>?

    private var isClosed = false
    private var endReason: AFPServerSessionEndReason = .clientClosed
    private var draining = false
    private var drainReply: Int32 = AFPResultCode.serverGoingDown.rawValue

    private var clock = DSISessionClock()
    private var serverRequestID: UInt16 = 1

    init(
        sessionID: UInt8,
        clientDescription: String,
        clientIPAddress: String,
        channel: any Channel,
        server: DSIServer
    ) {
        self.sessionID = sessionID
        self.clientDescription = clientDescription
        self.clientIPAddress = clientIPAddress
        self.channel = channel
        self.server = server
    }

    public nonisolated var workstationAddress: AppleTalkAddress? { nil }

    /// TCP/DSI supports AFP 3.0 / 3.1 / 3.2 alongside AFP 1.1–2.2.
    public nonisolated var supportsAFP3: Bool { true }

    /// TCP/DSI transport classification for per-transport UAM policies (`Netatalk #3280`).
    public nonisolated var transportKind: AFPTransportKind { .tcp }

    /// DSI reply quantum (128 KiB, matching `DSIOpenSession` Server Request Quantum).
    public nonisolated var maxReplyQuantum: Int { 131_072 }

    /// Per-client IP throttle key (`"tcp:<ip>"`) so distinct TCP/DSI clients are throttled
    /// independently rather than sharing the AppleTalk `nil` bucket.
    public nonisolated var clientThrottleKey: String { "tcp:\(clientIPAddress)" }

    func noteLogin(_ loggedIn: Bool) {
        clock.isLoggedIn = loggedIn
    }

    func noteActivity() {
        clock.noteActivity()
    }

    /// Enter or exit AFP 3.2 `FPZzzzz` (`0x7A`) sleep mode.
    public func setSleepMode(duration: Duration?) async {
        clock.setSleep(duration)
    }

    func nextAction(timing: ASPServerTiming, now: ContinuousClock.Instant) -> DSISessionClock.Action {
        clock.nextAction(timing: timing, now: now)
    }

    func enqueueCommand(
        dsiCommand: DSICommand,
        requestID: UInt16,
        afpPayload: Data,
        writeData: Data?,
        answered: @escaping @Sendable () -> Void
    ) {
        clock.noteActivity(isCommand: true)
        guard !isClosed else { return }

        guard let afpCode = afpPayload.first else {
            sendWireReply(dsiCommand: dsiCommand, requestID: requestID, errorCode: AFPResultCode.paramErr.rawValue, payload: Data(), answered: answered)
            return
        }

        if draining {
            sendWireReply(dsiCommand: dsiCommand, requestID: requestID, errorCode: drainReply, payload: Data(), answered: answered)
            return
        }

        let cmd = AFPIncomingCommand(commandCode: afpCode, payload: afpPayload, writeData: writeData)
        let req = QueuedRequest(dsiCommand: dsiCommand, requestID: requestID, command: cmd, answered: answered)

        if let waiter = commandWaiter {
            commandWaiter = nil
            currentRequest = req
            waiter.resume(returning: cmd)
        } else {
            pending.append(req)
        }
    }

    public func receiveCommand() async throws -> AFPIncomingCommand {
        if isClosed || draining {
            throw DSIServerError.sessionClosed
        }
        if !pending.isEmpty {
            let next = pending.removeFirst()
            currentRequest = next
            return next.command
        }
        return try await withCheckedThrowingContinuation { cont in
            if self.isClosed || self.draining {
                cont.resume(throwing: DSIServerError.sessionClosed)
                return
            }
            if !self.pending.isEmpty {
                let next = self.pending.removeFirst()
                self.currentRequest = next
                cont.resume(returning: next.command)
                return
            }
            self.commandWaiter = cont
        }
    }

    public func sendResponse(_ response: AFPServerResponse) async throws {
        guard let req = currentRequest else {
            throw DSIServerError.noPendingCommand
        }
        currentRequest = nil
        sendWireReply(
            dsiCommand: req.dsiCommand,
            requestID: req.requestID,
            errorCode: response.errorCode,
            payload: response.payload,
            answered: req.answered
        )
    }

    public func requestWriteData(bufferSize: Int) async throws -> Data {
        // DSIWrite delivers the entire write payload inline with the AFP command header.
        return Data()
    }

    public func sendAttention(_ flags: UInt16) async throws {
        guard !isClosed else { throw DSIServerError.sessionClosed }
        let reqID = nextServerReqID()
        let payload = Data([UInt8((flags >> 8) & 0xFF), UInt8(flags & 0xFF)])
        var pkt = DSIPacketBuilder.requestHeader(
            command: .attention,
            requestID: reqID,
            writeOffset: 0,
            payloadLength: UInt32(payload.count)
        )
        pkt.append(payload)
        DSIServer.writeToChannel(channel, data: pkt)
    }

    func sendTickle() {
        guard !isClosed else { return }
        let reqID = nextServerReqID()
        let pkt = DSIPacketBuilder.ticklePacket(requestID: reqID)
        DSIServer.writeToChannel(channel, data: pkt)
    }

    public func beginDrain(reply: Int32) async {
        draining = true
        drainReply = reply
        let queued = pending
        pending.removeAll()
        for req in queued {
            sendWireReply(dsiCommand: req.dsiCommand, requestID: req.requestID, errorCode: reply, payload: Data(), answered: req.answered)
        }
        if let waiter = commandWaiter {
            commandWaiter = nil
            waiter.resume(throwing: DSIServerError.sessionClosed)
        }
    }

    public func close() async {
        await server?.removeSession(sessionID)
        await terminate(reason: .serverStopped, sendCloseSession: true)
    }

    public func closeReason() async -> AFPServerSessionEndReason {
        endReason
    }

    func handleDisconnect() {
        guard !isClosed else { return }
        isClosed = true
        endReason = .clientClosed
        if let waiter = commandWaiter {
            commandWaiter = nil
            waiter.resume(throwing: DSIServerError.sessionClosed)
        }
        pending.removeAll()
    }

    /// Longest wait for the client to take the closing DSICloseSession.
    private static let closeSessionDeadline: TimeAmount = .seconds(2)

    /// End the session and close its connection.
    ///
    /// DSICloseSession expects no reply. It queues behind every reply not yet sent, so a client that stopped reading (asleep,
    /// unplugged) would hold it until TCP gives up, minutes later or never. After
    /// ``closeSessionDeadline`` the connection closes anyway, which fails the queued writes.
    func terminate(reason: AFPServerSessionEndReason, sendCloseSession: Bool) async {
        let wasClosed = isClosed
        isClosed = true
        endReason = reason

        if let waiter = commandWaiter {
            commandWaiter = nil
            waiter.resume(throwing: DSIServerError.sessionClosed)
        }
        pending.removeAll()

        if !wasClosed && sendCloseSession && channel.isActive {
            let pkt = DSIPacketBuilder.closeSessionPacket(requestID: nextServerReqID())
            let deadline = channel.eventLoop.scheduleTask(in: Self.closeSessionDeadline) { [channel] in
                channel.close(promise: nil)
            }
            defer { deadline.cancel() }
            try? await channel.eventLoop.flatSubmit { [channel] in
                guard channel.isActive else { return channel.eventLoop.makeSucceededVoidFuture() }
                var buf = channel.allocator.buffer(capacity: pkt.count)
                buf.writeBytes(pkt)
                return channel.writeAndFlush(buf)
            }.get()
        }
        if channel.isActive {
            try? await channel.close().get()
        }
    }

    private func sendWireReply(dsiCommand: DSICommand, requestID: UInt16, errorCode: Int32, payload: Data, answered: @escaping @Sendable () -> Void) {
        var reply = DSIPacketBuilder.replyHeader(
            command: dsiCommand,
            requestID: requestID,
            errorCode: UInt32(bitPattern: errorCode),
            payloadLength: UInt32(payload.count)
        )
        reply.append(payload)
        DSIServer.writeToChannel(channel, data: reply, sent: answered)
    }

    private func nextServerReqID() -> UInt16 {
        let id = serverRequestID
        serverRequestID = serverRequestID == UInt16.max ? 1 : serverRequestID + 1
        return id
    }
}

#endif // !os(WASI)
