// DSIConnectionHandler.swift
// AFPServer
//
// One TCP connection to the file server: reads its DSI packets and hands them on.

#if !os(WASI)
import Foundation
import NIOCore
import NIOPosix
import AFPProtocol
import AppleTalkCore
import Logging
import Utilities

/// Caps on simultaneous connections, so one host cannot use up the server's descriptors.
final class DSIConnectionLimiter: Sendable {
    /// AFP allows 255 sessions (one-byte session IDs); status queries come and go besides.
    static let maxTotal = 512
    static let maxPerPeer = 64
    private let connections = Locked((total: 0, byPeer: [String: Int]()))

    func admit(_ peer: String) -> Bool {
        connections.withLock {
            guard $0.total < Self.maxTotal, $0.byPeer[peer, default: 0] < Self.maxPerPeer else { return false }
            $0.total += 1
            $0.byPeer[peer, default: 0] += 1
            return true
        }
    }

    func left(_ peer: String) {
        connections.withLock {
            $0.total -= 1
            let count = $0.byPeer[peer, default: 1] - 1
            $0.byPeer[peer] = count > 0 ? count : nil
        }
    }
}

/// Reads DSI packets from one TCP connection and runs them in order.
///
/// Unchecked because SwiftNIO calls a handler only on its connection's event loop, where all its variables are used.
final class DSIConnectionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let logger = Logger(label: "com.codebutler.aftertalk.dsiserver.conn")
    private let server: DSIServer
    private let channel: any Channel
    /// No request exceeds the 128 KiB quantum the server offers in `DSIOpenSession` by more than
    /// its AFP header; twice that leaves room for clients that count differently.
    private var framer = DSIFramer(maxPayloadSize: 2 * 131_072)
    private var session: DSIServerSessionImpl?
    /// Packets reach the session through one consumer, in the order they arrived. (A task per
    /// packet has no ordering: a write could overtake the FPSetForkParms sent before it.)
    private let work: AsyncStream<@Sendable () async -> Void>.Continuation
    /// Requests accepted and not yet answered on the wire. At `maxUnanswered` the connection is
    /// not read any further until some are, so a client that sends without reading its replies
    /// holds a bounded amount of memory.
    private var unanswered = 0
    private static let maxUnanswered = 32
    /// A note that the client is alive waits for its turn. One is enough, however many tickles arrive meanwhile.
    private var activityNoted = false
    /// Queue packets that arrive on the same TCP segment right behind DSIOpenSession
    private var sessionSetupPending = false
    private var isChannelInactive = false
    private var deferredPackets: [DSIFramer.Packet] = []

    init(server: DSIServer, channel: any Channel) {
        self.server = server
        self.channel = channel
        let (stream, continuation) = AsyncStream.makeStream(of: (@Sendable () async -> Void).self)
        work = continuation
        Task { for await item in stream { await item() } }
    }

    /// The connection had its time to open a session. (On the event loop.)
    func closeIfNoSession() {
        if session == nil && !sessionSetupPending { channel.close(promise: nil) }
    }

    /// A request was accepted. (On the event loop.)
    private func accepted() {
        unanswered += 1
        if unanswered == Self.maxUnanswered {
            channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        }
    }

    /// The reply to a request was written, or never will be. (On the event loop.)
    private func answered() {
        unanswered -= 1
        if unanswered == Self.maxUnanswered - 1 {
            channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
    }

    /// The client sent something that gets no reply. (On the event loop.)
    private func noteActivity(of session: DSIServerSessionImpl) {
        guard !activityNoted else { return }
        activityNoted = true
        work.yield { [weak self, channel] in
            await session.noteActivity()
            channel.eventLoop.execute { [weak self] in self?.activityNoted = false }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        guard let bytes = buf.readBytes(length: buf.readableBytes), !bytes.isEmpty else { return }
        let chunk = Data(bytes)

        do {
            let packets = try framer.feed(chunk)
            for packet in packets {
                handlePacket(packet)
            }
        } catch {
            logger.warning("DSI framing error from \(channel.remoteAddress?.description ?? "unknown"): \(error)")
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        isChannelInactive = true
        sessionSetupPending = false
        let activeSession = session
        session = nil
        deferredPackets.removeAll()
        if let activeSession {
            work.yield { [server] in
                await server.removeSession(activeSession.sessionID)
                await activeSession.handleDisconnect()
            }
        }
        work.finish()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        logger.debug("DSI channel error: \(error)")
        context.close(promise: nil)
    }

    private func handlePacket(_ packet: DSIFramer.Packet) {
        if sessionSetupPending {
            guard deferredPackets.count < Self.maxUnanswered else {
                channel.close(promise: nil)
                return
            }
            deferredPackets.append(packet)
            return
        }

        // Ignore client replies to server-initiated DSIAttention / DSITickle
        if packet.header.isReply {
            if let activeSession = session {
                noteActivity(of: activeSession)
            }
            return
        }

        switch packet.header.command {
        case .getStatus: sendStatus(requestID: packet.header.requestID)
        case .openSession: openSession(requestID: packet.header.requestID)
        case .closeSession: closeSession(requestID: packet.header.requestID)
        case .command: runCommand(packet)
        case .write: runWrite(packet)
        case .tickle, .attention:
            if let activeSession = session {
                noteActivity(of: activeSession)
            }
        }
    }

    private func sendStatus(requestID: UInt16) {
        accepted()
        work.yield { [weak self, channel, server] in
            let info = (try? await server.handleGetStatus()) ?? Data()
            var reply = DSIPacketBuilder.replyHeader(
                command: .getStatus,
                requestID: requestID,
                errorCode: 0,
                payloadLength: UInt32(info.count)
            )
            reply.append(info)
            DSIServer.writeToChannel(channel, data: reply) { [weak self] in self?.answered() }
        }
    }

    private func sendError(_ code: AFPResultCode, to command: DSICommand, requestID: UInt16) {
        let reply = DSIPacketBuilder.replyHeader(
            command: command,
            requestID: requestID,
            errorCode: UInt32(bitPattern: code.rawValue),
            payloadLength: 0
        )
        accepted()
        DSIServer.writeToChannel(channel, data: reply) { [weak self] in self?.answered() }
    }

    /// Opens the connection's one session. Packets that arrive meanwhile wait until it is open.
    private func openSession(requestID: UInt16) {
        guard session == nil else { return sendError(.miscErr, to: .openSession, requestID: requestID) }
        sessionSetupPending = true
        Task { [weak self, channel, server] in
            let opened = await server.openSession(for: channel, requestID: requestID)
            channel.eventLoop.execute { [weak self] in
                if let self, self.finishOpening(opened) { return }
                // The client has gone.
                guard let opened else { return }
                Task {
                    await server.removeSession(opened.sessionID)
                    await opened.handleDisconnect()
                }
            }
        }
    }

    /// Takes over the new session and handles the packets that waited for it.
    /// - Returns: False if the connection has closed in the meantime.
    private func finishOpening(_ opened: DSIServerSessionImpl?) -> Bool {
        sessionSetupPending = false
        let waiting = deferredPackets
        deferredPackets.removeAll()
        guard !isChannelInactive, channel.isActive else { return false }
        session = opened
        for packet in waiting {
            handlePacket(packet)
        }
        return true
    }

    private func closeSession(requestID: UInt16) {
        let reply = DSIPacketBuilder.replyHeader(
            command: .closeSession,
            requestID: requestID,
            errorCode: 0,
            payloadLength: 0
        )
        DSIServer.writeToChannel(channel, data: reply)
        guard let activeSession = session else {
            channel.close(promise: nil)
            return
        }
        session = nil
        work.yield { [server] in
            await server.removeSession(activeSession.sessionID)
            await activeSession.terminate(reason: .clientClosed, sendCloseSession: false)
        }
    }

    private func runCommand(_ packet: DSIFramer.Packet) {
        enqueue(.command, requestID: packet.header.requestID, payload: packet.payload, writeData: nil)
    }

    /// A write has its command block first and then the data. The header says where the data starts.
    private func runWrite(_ packet: DSIFramer.Packet) {
        guard session != nil else {
            channel.close(promise: nil)
            return
        }
        let requestID = packet.header.requestID
        let dataOffset = Int(packet.header.errorCode)
        guard dataOffset >= 1, dataOffset <= packet.payload.count else {
            return sendError(.paramErr, to: .write, requestID: requestID)
        }
        enqueue(
            .write, requestID: requestID,
            payload: Data(packet.payload.prefix(dataOffset)),
            writeData: Data(packet.payload.dropFirst(dataOffset))
        )
    }

    /// Hands an AFP command to the session. Without a session the connection is closed.
    private func enqueue(_ command: DSICommand, requestID: UInt16, payload: Data, writeData: Data?) {
        guard let activeSession = session else {
            channel.close(promise: nil)
            return
        }
        accepted()
        work.yield { [weak self] in
            await activeSession.enqueueCommand(
                dsiCommand: command,
                requestID: requestID,
                afpPayload: payload,
                writeData: writeData,
                answered: { [weak self] in self?.answered() }
            )
        }
    }
}

#endif // !os(WASI)
