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

    /// Parse a dotted-quad IPv4 string into its 4 raw octets.
    public static func parseIPv4Octets(_ ip: String) -> [UInt8]? {
        let parts = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let bytes = parts.compactMap { UInt8($0) }
        return bytes.count == 4 ? bytes : nil
    }
}

// MARK: - Optional Bonjour Advertiser (macOS)

#if os(macOS)
/// Publishes `_afpovertcp._tcp.` and optional Time Machine `_adisk._tcp.` via Bonjour
/// (`NetService`) on macOS when TCP serving is active.
///
/// Per Apple's Time Machine Network Interface Specification and RFC 6763:
/// - `_afpovertcp._tcp.` advertises the actual DSI/TCP port (default `548`).
/// - `_adisk._tcp.` is published on discard port `9` with `sys=waMA=...,adVF=0x100` and
///   `dk<N>=adVN=...,adVF=0x81` TXT records whenever at least one shared volume is marked
///   as a Time Machine target, and unpublished immediately if all Time Machine volumes are
///   removed or toggled off.
final class DSIBonjourAdvertiser: NSObject, NetServiceDelegate, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.dsibonjour")
    private var afpService: NetService?
    private var adiskService: NetService?
    private var advertisedName: String = ""
    private let lock = NSLock()

    func start(
        name: String,
        port: UInt16,
        timeMachineVolumes: [AFPTimeMachineVolumeTarget] = [],
        macAddress: String = ""
    ) {
        stop()
        lock.withLock {
            self.advertisedName = name
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let svc = NetService(domain: "local.", type: "_afpovertcp._tcp.", name: name, port: Int32(port))
            unsafe svc.delegate = self
            svc.schedule(in: .main, forMode: .common)
            svc.publish()
            self.lock.withLock {
                self.afpService = svc
            }
            self.logger.info("Advertising Bonjour _afpovertcp._tcp '\(name)' on port \(port)")
            self.applyAdiskOnMain(name: name, volumes: timeMachineVolumes, macAddress: macAddress)
        }
    }

    /// Dynamically publish, update TXT records on, or unpublish `_adisk._tcp.` when the set
    /// of Time Machine target volumes changes while the AFP server is running.
    func updateTimeMachineVolumes(
        _ volumes: [AFPTimeMachineVolumeTarget],
        macAddress: String
    ) {
        let name = lock.withLock { advertisedName }
        guard !name.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            self?.applyAdiskOnMain(name: name, volumes: volumes, macAddress: macAddress)
        }
    }

    private func applyAdiskOnMain(
        name: String,
        volumes: [AFPTimeMachineVolumeTarget],
        macAddress: String
    ) {
        let txtDict = AFPTimeMachineAdvertisement.txtRecordDictionary(
            macAddress: macAddress,
            volumes: volumes,
            fallbackServerName: name
        )
        guard !txtDict.isEmpty else {
            // No Time Machine volumes active: stop any existing `_adisk._tcp.` advertisement.
            let existing = lock.withLock { () -> NetService? in
                let s = adiskService
                adiskService = nil
                return s
            }
            if let existing {
                existing.stop()
                existing.remove(from: .main, forMode: .common)
                logger.info("Stopped Bonjour _adisk._tcp advertisement (no Time Machine volumes)")
            }
            return
        }

        let txtData = NetService.data(fromTXTRecord: txtDict)
        let current = lock.withLock { adiskService }
        if let current {
            current.setTXTRecord(txtData)
            logger.info("Updated Bonjour _adisk._tcp '\(name)' TXT records (\(volumes.count) Time Machine volume(s))")
        } else {
            let adisk = NetService(
                domain: "local.",
                type: AFPTimeMachineAdvertisement.serviceType,
                name: name,
                port: Int32(AFPTimeMachineAdvertisement.port)
            )
            unsafe adisk.delegate = self
            adisk.setTXTRecord(txtData)
            adisk.schedule(in: .main, forMode: .common)
            adisk.publish()
            lock.withLock {
                self.adiskService = adisk
            }
            logger.info("Advertising Bonjour _adisk._tcp '\(name)' on port \(AFPTimeMachineAdvertisement.port) (\(volumes.count) Time Machine volume(s))")
        }
    }

    func stop() {
        lock.withLock {
            advertisedName = ""
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let (afp, adisk) = self.lock.withLock { () -> (NetService?, NetService?) in
                let pair = (self.afpService, self.adiskService)
                self.afpService = nil
                self.adiskService = nil
                return pair
            }
            if let afp {
                afp.stop()
                afp.remove(from: .main, forMode: .common)
            }
            if let adisk {
                adisk.stop()
                adisk.remove(from: .main, forMode: .common)
            }
        }
    }

    func netServiceDidPublish(_ sender: NetService) {
        logger.debug("Bonjour published: \(sender.name).\(sender.type)\(sender.domain)")
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        logger.warning("Bonjour publish failed for '\(sender.name)' (\(sender.type)): \(errorDict)")
    }
}
#endif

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

    private var serverInfoPayload = Data()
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
    /// Time a session has to log in. Generous: a person may be typing the password.
    private static let loginDeadline: Duration = .seconds(600)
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

    public func setServerInfo(_ payload: Data) {
        self.serverInfoPayload = payload
    }

    public func handleGetStatus() async throws -> Data {
        serverInfoPayload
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
                    // A connection that never opens a session does not stay.
                    channel.eventLoop.scheduleTask(in: Self.openSessionDeadline) {
                        (try? channel.pipeline.syncOperations.handler(type: DSIConnectionHandler.self))?.closeIfNoSession()
                    }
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
            if await session.isSleeping(now: now) {
                continue
            }
            let idle = await session.idleDuration(now: now)
            if await session.isOverdue(now: now, limit: Self.loginDeadline) {
                logger.info("DSI session \(session.sessionID) never logged in; closing it")
                removeSession(session.sessionID)
                expired.append(session)
            } else if idle >= timing.maintenanceTimeout {
                logger.info("DSI session \(session.sessionID) timed out after \(idle)")
                removeSession(session.sessionID)
                expired.append(session)
            } else {
                await session.sendTickle()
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

/// Caps on simultaneous connections, so one host cannot use up the server's descriptors.
private final class DSIConnectionLimiter: @unchecked Sendable {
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

// MARK: - Per-Connection NIO Channel Handler

private final class DSIConnectionHandler: ChannelInboundHandler, @unchecked Sendable {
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
                work.yield { await activeSession.noteActivity() }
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
                work.yield { await activeSession.noteActivity() }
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
                work.yield { await activeSession.noteActivity() }
            }
        }
    }
}

// MARK: - DSI Server Session Implementation

/// Server end of one AFP over TCP (DSI) session.
actor DSIServerSessionImpl: AFPServerSession {
    public nonisolated let sessionID: UInt8
    public nonisolated let clientDescription: String
    /// Remote client IP address (without ephemeral TCP port) used to bucket `AFPLoginThrottle`
    /// independently per TCP client instead of collapsing all TCP clients onto key `0`.
    public nonisolated let clientIPAddress: String

    private let channel: any Channel
    private weak var server: DSIServer?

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

    private var lastActivity: ContinuousClock.Instant = .now
    /// Deadline until which this session is exempt from DSI tickle/idle timeout after `FPZzzzz` (`0x7A`).
    private var sleepDeadline: ContinuousClock.Instant?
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

    private let openedAt = ContinuousClock.now
    private var isLoggedIn = false

    func noteLogin(_ loggedIn: Bool) {
        isLoggedIn = loggedIn
    }

    /// Open for longer than `limit` without a login.
    func isOverdue(now: ContinuousClock.Instant, limit: Duration) -> Bool {
        !isLoggedIn && now - openedAt > limit
    }

    func noteActivity() {
        lastActivity = .now
    }

    /// Enter or exit AFP 3.2 `FPZzzzz` (`0x7A`) sleep mode. While `now < sleepDeadline`,
    /// `DSIServer.maintainSessions()` will not disconnect this session for tickle inactivity.
    public func setSleepMode(duration: Duration?) async {
        lastActivity = .now
        if let duration {
            sleepDeadline = ContinuousClock.now + duration
        } else {
            sleepDeadline = nil
        }
    }

    func isSleeping(now: ContinuousClock.Instant) -> Bool {
        guard let deadline = sleepDeadline else { return false }
        if now < deadline {
            return true
        }
        // Sleep window expired; resume normal idle tracking starting from deadline.
        sleepDeadline = nil
        lastActivity = deadline
        return false
    }

    func idleDuration(now: ContinuousClock.Instant) -> Duration {
        now - lastActivity
    }

    func enqueueCommand(
        dsiCommand: DSICommand,
        requestID: UInt16,
        afpPayload: Data,
        writeData: Data?,
        answered: @escaping @Sendable () -> Void
    ) {
        lastActivity = .now
        // Any subsequent AFP command wakes the session out of FPZzzzz sleep mode.
        sleepDeadline = nil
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
