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
final class DSIConnectionLimiter: @unchecked Sendable {
    /// AFP allows 255 sessions (one-byte session IDs); status queries come and go besides.
    static let maxTotal = 512
    static let maxPerPeer = 64
    private let lock = PlatformLock()
    private var total = 0
    private var byPeer: [String: Int] = [:]

    func admit(_ peer: String) -> Bool {
        lock.withLock {
            guard total < Self.maxTotal, byPeer[peer, default: 0] < Self.maxPerPeer else { return false }
            total += 1
            byPeer[peer, default: 0] += 1
            return true
        }
    }

    func left(_ peer: String) {
        lock.withLock {
            total -= 1
            let count = byPeer[peer, default: 1] - 1
            byPeer[peer] = count > 0 ? count : nil
        }
    }
}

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
        case .getStatus:
            let reqID = packet.header.requestID
            let ch = self.channel
            let srv = self.server
            accepted()
            work.yield { [weak self] in
                let info = (try? await srv.handleGetStatus()) ?? Data()
                var reply = DSIPacketBuilder.replyHeader(
                    command: .getStatus,
                    requestID: reqID,
                    errorCode: 0,
                    payloadLength: UInt32(info.count)
                )
                reply.append(info)
                DSIServer.writeToChannel(ch, data: reply) { [weak self] in self?.answered() }
            }

        case .openSession:
            guard session == nil else {
                // Already open on this TCP connection
                let errReply = DSIPacketBuilder.replyHeader(
                    command: .openSession,
                    requestID: packet.header.requestID,
                    errorCode: UInt32(bitPattern: AFPResultCode.miscErr.rawValue),
                    payloadLength: 0
                )
                accepted()
                DSIServer.writeToChannel(channel, data: errReply) { [weak self] in self?.answered() }
                return
            }
            sessionSetupPending = true
            let reqID = packet.header.requestID
            let ch = self.channel
            let srv = self.server
            Task { [weak self] in
                let opened = await srv.openSession(for: ch, requestID: reqID)
                ch.eventLoop.execute { [weak self] in
                    guard let self else {
                        if let opened {
                            Task {
                                await srv.removeSession(opened.sessionID)
                                await opened.handleDisconnect()
                            }
                        }
                        return
                    }
                    if self.isChannelInactive || !ch.isActive {
                        self.sessionSetupPending = false
                        self.deferredPackets.removeAll()
                        if let opened {
                            Task {
                                await srv.removeSession(opened.sessionID)
                                await opened.handleDisconnect()
                            }
                        }
                        return
                    }
                    self.session = opened
                    self.sessionSetupPending = false
                    let pending = self.deferredPackets
                    self.deferredPackets.removeAll()
                    for pkt in pending {
                        self.handlePacket(pkt)
                    }
                }
            }

        case .tickle:
            if let activeSession = session {
                noteActivity(of: activeSession)
            }

        case .closeSession:
            let reply = DSIPacketBuilder.replyHeader(
                command: .closeSession,
                requestID: packet.header.requestID,
                errorCode: 0,
                payloadLength: 0
            )
            DSIServer.writeToChannel(channel, data: reply)
            let activeSession = session
            session = nil
            if let activeSession {
                work.yield { [server] in
                    await server.removeSession(activeSession.sessionID)
                    await activeSession.terminate(reason: .clientClosed, sendCloseSession: false)
                }
            } else {
                channel.close(promise: nil)
            }

        case .command:
            guard let activeSession = session else {
                channel.close(promise: nil)
                return
            }
            let reqID = packet.header.requestID
            let payload = packet.payload
            accepted()
            work.yield { [weak self] in
                await activeSession.enqueueCommand(
                    dsiCommand: .command,
                    requestID: reqID,
                    afpPayload: payload,
                    writeData: nil,
                    answered: { [weak self] in self?.answered() }
                )
            }

        case .write:
            guard let activeSession = session else {
                channel.close(promise: nil)
                return
            }
            let reqID = packet.header.requestID
            let dataOffset = Int(packet.header.errorCode)
            guard dataOffset >= 1, dataOffset <= packet.payload.count else {
                let errReply = DSIPacketBuilder.replyHeader(
                    command: .write,
                    requestID: reqID,
                    errorCode: UInt32(bitPattern: AFPResultCode.paramErr.rawValue),
                    payloadLength: 0
                )
                accepted()
                DSIServer.writeToChannel(channel, data: errReply) { [weak self] in self?.answered() }
                return
            }
            let base = packet.payload.startIndex
            let afpPayload = Data(packet.payload[base..<(base + dataOffset)])
            let writeBody = Data(packet.payload[(base + dataOffset)..<packet.payload.endIndex])
            accepted()
            work.yield { [weak self] in
                await activeSession.enqueueCommand(
                    dsiCommand: .write,
                    requestID: reqID,
                    afpPayload: afpPayload,
                    writeData: writeBody,
                    answered: { [weak self] in self?.answered() }
                )
            }

        case .attention:
            if let activeSession = session {
                noteActivity(of: activeSession)
            }
        }
    }
}

#endif // !os(WASI)
