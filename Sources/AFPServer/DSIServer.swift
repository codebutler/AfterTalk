// DSIServer.swift
// AFPServer
//
// SwiftNIO TCP/DSI (port 548) AFP server transport implementing AFPServerTransport
// and AFPServerSession. Handles DSIGetStatus, DSIOpenSession, DSICommand, DSIWrite,
// DSITickle, DSICloseSession, and DSIAttention, plus optional Bonjour (_afpovertcp._tcp)
// advertisement on macOS and local IPv4 enumeration for FPGetSrvrInfo.

#if !os(WASI)

public import Foundation
import NIOCore
import NIOPosix
import AFPProtocol
import AppleTalkCore
import Logging
import Utilities

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Errors

/// Reasons the AFP over TCP server cannot start or go on with a session.
public enum DSIServerError: Error, LocalizedError, Sendable {
    case sessionClosed
    case noPendingCommand
    case invalidWriteOffset
    case bindFailed(String)
    case tooManyConnections

    public var errorDescription: String? {
        switch self {
        case .sessionClosed: return "DSI session closed"
        case .noPendingCommand: return "No pending DSI command to reply to"
        case .invalidWriteOffset: return "Invalid DSIWrite dataOffset"
        case .bindFailed(let msg): return "Failed to bind DSI TCP listener: \(msg)"
        case .tooManyConnections: return "Too many DSI connections"
        }
    }
}

// MARK: - Local IPv4 Discovery Helper

/// Discover active, non-loopback IPv4 addresses on the host for `FPGetSrvrInfo`
/// network address advertisement (AFP 2.2 tag `0x01` / `0x02`).
public enum DSINetworkAddressHelper {
    public static func localIPv4Addresses() -> [String] {
        SLPNetworkInterfaceHelper.localIPv4Addresses()
    }
}

// MARK: - DSI Server Transport

/// SwiftNIO AFP-over-TCP (DSI, port 548) server transport.
public actor DSIServer: AFPServerTransport {
    private let logger = Logger(label: "com.codebutler.aftertalk.dsiserver")

    public let serverName: String
    public let bindHost: String
    public let requestedPort: UInt16
    public let serverRequestQuantum: UInt32
    public let serverAttentionQuantum: UInt32
    private let timing: ASPServerTiming

    /// The actual bound TCP port (useful when `requestedPort == 0`).
    public private(set) var boundPort: UInt16 = 0

    private var serverInfo: (@Sendable () -> Data)?
    /// Clients that asked before ``setServerInfo(_:)``.
    private var serverInfoWaiters: [CheckedContinuation<Void, Never>] = []
    private var serverChannel: (any Channel)?
    private var isRunning = false
    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0
    private var acceptingSessions = true

    private var sessions: [UInt8: DSIServerSessionImpl] = [:]
    private var nextSessionID: UInt8 = 1
    private let connectionLimiter = DSIConnectionLimiter()
    /// Time a new connection has to open a session (`DSIGetStatus` connections close at once).
    private static let openSessionDeadline: TimeAmount = .seconds(60)
    private var maintenanceTask: Task<Void, Never>?

    private let sessionStream: AsyncStream<any AFPServerSession>
    private let sessionContinuation: AsyncStream<any AFPServerSession>.Continuation

    public nonisolated var incomingSessions: AsyncStream<any AFPServerSession> {
        sessionStream
    }

    public init(
        name: String,
        host: String = "0.0.0.0",
        port: UInt16 = 548,
        serverRequestQuantum: UInt32 = 131_072,
        serverAttentionQuantum: UInt32 = 1024,
        timing: ASPServerTiming = .standard
    ) {
        self.serverName = name
        self.bindHost = host
        self.requestedPort = port
        self.serverRequestQuantum = serverRequestQuantum
        self.serverAttentionQuantum = serverAttentionQuantum
        self.timing = timing

        let (stream, cont) = AsyncStream.makeStream(of: (any AFPServerSession).self)
        self.sessionStream = stream
        self.sessionContinuation = cont
    }

    /// Sets what builds the reply to `DSIGetStatus`, each time a client asks.
    public func setServerInfo(_ build: @escaping @Sendable () -> Data) {
        serverInfo = build
        resumeServerInfoWaiters()
    }

    /// The reply to `DSIGetStatus`. The port is open a moment before the server knows its reply, which contains the
    /// port, so an early client waits. An empty reply would look like a broken server.
    public func handleGetStatus() async throws -> Data {
        if serverInfo == nil, isRunning || isStarting {
            await withCheckedContinuation { serverInfoWaiters.append($0) }
        }
        return serverInfo?() ?? Data()
    }

    private func resumeServerInfoWaiters() {
        for waiter in serverInfoWaiters { waiter.resume() }
        serverInfoWaiters.removeAll()
    }

    public var sessionIDs: [UInt8] {
        Array(sessions.keys).sorted()
    }

    public func startListening() async throws {
        guard !isRunning, !isStarting else { return }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }
        let group = NIOSingletons.posixEventLoopGroup
        let server = self
        let limiter = connectionLimiter

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 64)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let peer = channel.remoteAddress?.ipAddress ?? ""
                    guard limiter.admit(peer) else { throw DSIServerError.tooManyConnections }
                    channel.closeFuture.whenComplete { _ in limiter.left(peer) }
                    // A connection that never opens a session does not stay. The scheduled task
                    // captures the channel, so cancel it when the channel closes early (below);
                    // otherwise the channel, with its receive allocator and any unsent writes, would
                    // be held until the timer fires up to a minute after the connection has gone.
                    let openSessionDeadlineTask = channel.eventLoop.scheduleTask(in: Self.openSessionDeadline) {
                        (try? channel.pipeline.syncOperations.handler(type: DSIConnectionHandler.self))?.closeIfNoSession()
                    }
                    channel.closeFuture.whenComplete { _ in openSessionDeadlineTask.cancel() }
                    try channel.pipeline.syncOperations.addHandler(DSIConnectionHandler(server: server, channel: channel))
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)

        do {
            let channel = try await bootstrap.bind(host: bindHost, port: Int(requestedPort)).get()
            guard lifecycleGeneration == gen else {
                try? await channel.close().get()
                throw CancellationError()
            }
            self.serverChannel = channel
            self.boundPort = UInt16(channel.localAddress?.port ?? Int(requestedPort))
            self.isRunning = true
            self.acceptingSessions = true
            self.maintenanceTask = Task { await self.runMaintenance() }
            logger.info("DSIServer listening on \(bindHost):\(boundPort)")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DSIServerError.bindFailed("\(bindHost):\(requestedPort): \(error)")
        }
    }

    public func stopAcceptingSessions() {
        acceptingSessions = false
    }

    public func closeAllSessions(reason: AFPServerSessionEndReason = .serverStopped) async {
        acceptingSessions = false
        let active = Array(sessions.values)
        sessions.removeAll()
        await Self.terminate(active, reason: reason)
    }

    public func stopListening() async {
        lifecycleGeneration &+= 1
        isStarting = false
        resumeServerInfoWaiters()
        guard isRunning || serverChannel != nil else { return }
        isRunning = false
        acceptingSessions = false
        maintenanceTask?.cancel()
        maintenanceTask = nil

        await closeAllSessions(reason: .serverStopped)

        if let ch = serverChannel {
            serverChannel = nil
            if ch.isActive {
                try? await ch.close().get()
            }
        }
        sessionContinuation.finish()
        logger.info("DSIServer stopped")
    }

    @discardableResult
    public func sendAttention(sessionID: UInt8, code: UInt16) async -> Bool {
        guard let session = sessions[sessionID] else { return false }
        do {
            try await session.sendAttention(code)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Internal Session Coordination

    func openSession(
        for channel: any Channel,
        requestID: UInt16
    ) -> DSIServerSessionImpl? {
        guard acceptingSessions else {
            let errReply = DSIPacketBuilder.replyHeader(
                command: .openSession,
                requestID: requestID,
                errorCode: UInt32(bitPattern: AFPResultCode.serverGoingDown.rawValue),
                payloadLength: 0
            )
            Self.writeToChannel(channel, data: errReply)
            channel.close(promise: nil)
            return nil
        }

        guard let sid = allocateSessionID() else {
            let errReply = DSIPacketBuilder.replyHeader(
                command: .openSession,
                requestID: requestID,
                errorCode: UInt32(bitPattern: AFPResultCode.miscErr.rawValue),
                payloadLength: 0
            )
            Self.writeToChannel(channel, data: errReply)
            channel.close(promise: nil)
            return nil
        }

        let peerDesc = Self.describePeer(channel.remoteAddress)
        let peerIP = channel.remoteAddress?.ipAddress ?? peerDesc
        let session = DSIServerSessionImpl(
            sessionID: sid,
            clientDescription: peerDesc,
            clientIPAddress: peerIP,
            channel: channel,
            server: self
        )
        sessions[sid] = session

        // Build DSIOpenSession reply options:
        //   Option 0x00 (len 4): Server Request Quantum
        //   Option 0x01 (len 4): Server Attention Quantum
        var options = Data(capacity: 12)
        options.append(0x00)
        options.append(0x04)
        options.append(contentsOf: serverRequestQuantum.bigEndianBytes)
        options.append(0x01)
        options.append(0x04)
        options.append(contentsOf: serverAttentionQuantum.bigEndianBytes)

        var reply = DSIPacketBuilder.replyHeader(
            command: .openSession,
            requestID: requestID,
            errorCode: 0,
            payloadLength: UInt32(options.count)
        )
        reply.append(options)
        Self.writeToChannel(channel, data: reply)

        sessionContinuation.yield(session)
        logger.info("DSI session \(sid) opened from \(peerDesc)")
        return session
    }

    func removeSession(_ sessionID: UInt8) {
        sessions.removeValue(forKey: sessionID)
    }

    private func allocateSessionID() -> UInt8? {
        for _ in 0..<255 {
            let candidate = nextSessionID
            nextSessionID = nextSessionID == 255 ? 1 : nextSessionID + 1
            if sessions[candidate] == nil {
                return candidate
            }
        }
        return nil
    }

    private func runMaintenance() async {
        while !Task.isCancelled && isRunning {
            try? await Task.sleep(for: timing.tickleInterval)
            guard !Task.isCancelled && isRunning else { break }
            await maintainSessions()
        }
    }

    func maintainSessions() async {
        let now = ContinuousClock.now
        let snapshot = Array(sessions.values)
        var expired: [DSIServerSessionImpl] = []
        for session in snapshot {
            switch await session.nextAction(timing: timing, now: now) {
            case .wait:
                break
            case .sendTickle:
                await session.sendTickle()
            case .closeNeverLoggedIn:
                logger.info("DSI session \(session.sessionID) never logged in; closing it")
                removeSession(session.sessionID)
                expired.append(session)
            case .closeSilent:
                logger.info("DSI session \(session.sessionID) has been silent for too long; closing it")
                removeSession(session.sessionID)
                expired.append(session)
            }
        }
        // Last, so that no session waits for its tickle behind one that is slow to close.
        await Self.terminate(expired, reason: .timedOut)
    }

    /// End `sessions` at the same time: one client that stopped reading holds up only itself.
    private static func terminate(_ sessions: [DSIServerSessionImpl], reason: AFPServerSessionEndReason) async {
        await withTaskGroup(of: Void.self) { group in
            for session in sessions {
                group.addTask { await session.terminate(reason: reason, sendCloseSession: true) }
            }
        }
    }

    /// Send `data`; `sent` runs on the event loop once it is written, or cannot be.
    static func writeToChannel(_ channel: any Channel, data: Data, sent: (@Sendable () -> Void)? = nil) {
        channel.eventLoop.execute {
            guard channel.isActive else {
                sent?()
                return
            }
            var buf = channel.allocator.buffer(capacity: data.count)
            buf.writeBytes(data)
            channel.writeAndFlush(buf).whenComplete { _ in sent?() }
        }
    }

    private static func describePeer(_ address: SocketAddress?) -> String {
        guard let address else { return "TCP" }
        if let ip = address.ipAddress, let port = address.port {
            return "\(ip):\(port)"
        }
        return address.description
    }
}

#endif // !os(WASI)
