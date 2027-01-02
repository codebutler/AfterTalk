// LPRServer.swift
// PAPProtocol
//
// SwiftNIO RFC 1179 Line Printer Daemon (LPD / LPR) TCP virtual print server
// (default TCP port 515) for Classic Mac OS 8.1–9 LaserWriter 8.5.1+ Desktop
// Printer Utility (LPR) and standard Unix/macOS `lpr` / `lpq` clients.
//
// Specification references:
// - RFC 1179 §3.1: TCP transport on port 515 (`printer`)
// - RFC 1179 §5.1–§5.5: Daemon commands & §5.3–§5.4 plain-text queue status
// - RFC 1179 §6.1–§6.3: Receive-job subcommands & single-octet 0x00 ACK framing
// - Classic Mac OS 8.1 LaserWriter 8.5.1 (`PrintingLib` v8.5.1 / `PCFSharedLib68K.pef`):
//   sends data file first (`0x03 <len> dfA...`) then control file (`0x02 <len> cfA...`).
//   A bounded shortfall idle timer (`shortfallIdleTimeout`) completes fixed-length transfers
//   that sent their trailing `0x00` terminator 1–4 bytes early and are waiting in
//   `send_LPRHandshake(conn, 1)` (`0x4afa`) for our `0x00` ACK, breaking the PR #142 deadlock.
// - Later streaming LPR clients (`count == 0`): TCP write half-close (`allowRemoteHalfClosure`)
//   terminates `0`-length streaming data files, expecting a final `0x00` ACK before close.

#if !os(WASI)

public import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import Logging
import AppleTalkCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let lprServerLogger = Logger(label: "com.codebutler.aftertalk.lpr.server")

// MARK: - Configuration & Errors

/// Runtime configuration for ``LPRServer``.
///
/// Defaults to RFC 1179 §3.1 TCP port `515` on all interfaces (`0.0.0.0`), with safety limits
/// from ``LPRConstants`` for control files (§6.2) and data files (§6.3).
public struct LPRServerConfiguration: Sendable, Equatable {
    /// Human-readable printer name reported in RFC 1179 §5.3/§5.4 queue status replies.
    public var printerName: String
    /// Local IPv4/IPv6 bind address (default `"0.0.0.0"` to listen on all IPv4 interfaces).
    public var bindHost: String
    /// TCP port to listen on (RFC 1179 §3.1 default `515`; `0` requests an OS ephemeral port).
    public var port: UInt16
    /// Maximum accepted RFC 1179 §6.2 control file byte count per connection.
    public var maxControlFileBytes: Int
    /// Maximum accepted RFC 1179 §6.3 data byte count per connection, over all data files.
    public var maxDataFileBytes: Int
    /// Maximum wire-byte shortfall tolerated on fixed-length RFC 1179 §6.2/§6.3 files when the
    /// client sends its trailing `0x00` terminator early (Classic Mac OS 8.1 `PCFSharedLib68K.pef`).
    public var maxShortfallBytes: Int
    /// Idle grace period (seconds) before committing a shortfall-with-terminator fixed-length file
    /// and returning `0x00` ACK to unblock clients waiting in `ESTABLISHED` state (set `0` to disable).
    public var shortfallIdleTimeout: TimeInterval
    /// Maximum simultaneous client connections; further ones are closed at once.
    public var maxConnections: Int
    /// Maximum bytes buffered over all connections and undelivered jobs. A connection whose data
    /// would exceed it is closed.
    public var maxTotalBufferedBytes: Int
    /// Seconds a connection may stay silent before it is closed (`0` disables the timeout). One that
    /// has not sent anything yet gets at most ``LPRServer/firstCommandTimeout``.
    public var connectionIdleTimeout: TimeInterval

    /// Create an LPR server configuration.
    public init(
        printerName: String = "AfterTalk LaserWriter",
        bindHost: String = "0.0.0.0",
        port: UInt16 = LPRConstants.defaultPort,
        maxControlFileBytes: Int = LPRConstants.defaultMaxControlFileBytes,
        maxDataFileBytes: Int = LPRConstants.defaultMaxDataFileBytes,
        maxShortfallBytes: Int = LPRConstants.defaultMaxShortfallBytes,
        shortfallIdleTimeout: TimeInterval = LPRConstants.defaultShortfallIdleTimeoutSeconds,
        maxConnections: Int = 32,
        maxTotalBufferedBytes: Int = 512 * 1024 * 1024,
        connectionIdleTimeout: TimeInterval = 300
    ) {
        self.maxConnections = max(1, maxConnections)
        self.maxTotalBufferedBytes = max(1, maxTotalBufferedBytes)
        self.connectionIdleTimeout = max(0, connectionIdleTimeout)
        self.printerName = printerName
        self.bindHost = bindHost
        self.port = port
        self.maxControlFileBytes = maxControlFileBytes
        self.maxDataFileBytes = maxDataFileBytes
        self.maxShortfallBytes = max(0, maxShortfallBytes)
        self.shortfallIdleTimeout = max(0, shortfallIdleTimeout)
    }
}

/// Bind and startup errors thrown by ``LPRServer/start()``.
///
/// Classifies common POSIX socket errors (`EACCES`/`EPERM` on privileged port 515 per RFC 1179
/// §3.1, and `EADDRINUSE` when CUPS `cups-lpd` or another daemon holds port 515) into actionable
/// messages.
public enum LPRServerError: Error, LocalizedError, Sendable, Equatable {
    /// OS denied binding a privileged port (< 1024, such as RFC 1179 §3.1 port 515).
    case privilegedPortDenied(port: UInt16)
    /// Another process (e.g. `cups-lpd` or `lpd`) is already bound to `port`.
    case addressInUse(port: UInt16)
    /// Generic TCP listener bind failure with underlying error detail.
    case bindFailed(String)

    /// Actionable human-readable description suitable for CLI errors and GUI alerts.
    public var errorDescription: String? {
        switch self {
        case .privilegedPortDenied(let port):
            return "Cannot bind LPR port \(port): ports below 1024 require elevated privileges. Run with sudo or choose an unprivileged port such as 1515."
        case .addressInUse(let port):
            return "Cannot bind LPR port \(port): address is already in use. Stop any existing LPD/CUPS LPR service or choose another port."
        case .bindFailed(let detail):
            return "Failed to bind LPR TCP listener: \(detail)"
        }
    }
}

// MARK: - Network Helper

/// Host network interface helpers for displaying reachable IPv4 addresses to Classic Mac users
/// configuring Mac OS 8.1–9 Desktop Printer Utility (LPR).
public enum LPRNetworkHelper {
    /// Discover active, non-loopback, non-link-local IPv4 addresses on the host.
    ///
    /// Enumerates `getifaddrs(3)` entries where `IFF_UP` is set, `IFF_LOOPBACK` is clear,
    /// `sa_family == AF_INET`, and the address is not IPv4 link-local (`169.254.0.0/16`, RFC 3927).
    public static func localIPv4Addresses() -> [String] {
        SLPNetworkInterfaceHelper.localIPv4Addresses()
    }
}

// MARK: - LPR TCP Server Actor

/// SwiftNIO RFC 1179 Line Printer Daemon (LPD / LPR) virtual print server actor.
///
/// Accepts TCP connections on `configuration.bindHost:configuration.port` (default port 515 per
/// RFC 1179 §3.1), drives one ``LPRSessionStateMachine`` per connection on a single-threaded
/// `MultiThreadedEventLoopGroup`, and delivers completed ``LPRReceivedJob`` instances to
/// `onJobReceived`.
///
/// Supports both standard fixed-length RFC 1179 §6.3 transfers and Apple LaserWriter 8.5.1+
/// `0`-length stream-until-EOF transfers by enabling TCP `allowRemoteHalfClosure`.
public actor LPRServer {
    /// Seconds a new connection has for its first byte.
    static let firstCommandTimeout: Int64 = 30

    /// Immutable server configuration provided at initialization.
    public let configuration: LPRServerConfiguration
    private let onJobReceived: (@Sendable (LPRReceivedJob) async -> Void)?

    /// Actual bound TCP port (useful when `configuration.port == 0` requests an ephemeral port).
    public private(set) var boundPort: UInt16 = 0
    /// Whether the TCP listener socket is currently active.
    public private(set) var isRunning = false
    /// Total number of completed print jobs delivered since server creation.
    public private(set) var completedJobCount: Int = 0

    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var serverChannel: (any Channel)?
    private var activeChannels: [ObjectIdentifier: any Channel] = [:]
    fileprivate let deliveries = PrintJobDeliveries()
    /// Connections that are sending a job, for the queue status.
    fileprivate let connectionsSendingJobs = NIOLockedValueBox(0)

    /// Create an LPR server actor with the given configuration and optional job delivery callback.
    public init(
        configuration: LPRServerConfiguration = LPRServerConfiguration(),
        onJobReceived: (@Sendable (LPRReceivedJob) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.onJobReceived = onJobReceived
    }

    /// Number of currently open client TCP connections.
    public var activeConnectionCount: Int {
        activeChannels.count
    }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start listening for RFC 1179 TCP connections and return the actual bound TCP port.
    ///
    /// Idempotent when already running. Translates POSIX bind failures into ``LPRServerError``.
    @discardableResult
    public func start() async throws -> UInt16 {
        guard !isRunning else { return boundPort }
        guard !isStarting else {
            throw LPRServerError.bindFailed("LPRServer start already in progress")
        }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let server = self
        let config = configuration
        let budget = ServerResourceBudget(
            maxConnections: config.maxConnections,
            maxBytes: config.maxTotalBufferedBytes
        )

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 64)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let handler = LPRConnectionHandler(
                        server: server, configuration: config, channel: channel, budget: budget
                    )
                    try channel.pipeline.syncOperations.addHandler(handler)
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            // Disable Nagle's algorithm so single-byte RFC 1179 §5/§6 0x00 ACK octets flush immediately.
            .childChannelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            // Keep outbound half open when a client sends FIN (required for Apple LaserWriter 8.5.1+
            // 0-length streaming where the server must still send its final 0x00 ACK after client EOF).
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)

        do {
            let channel = try await bootstrap.bind(host: config.bindHost, port: Int(config.port)).get()
            guard lifecycleGeneration == gen else {
                try? await channel.close().get()
                try? await group.shutdownGracefully()
                throw CancellationError()
            }
            self.eventLoopGroup = group
            self.serverChannel = channel
            self.boundPort = UInt16(channel.localAddress?.port ?? Int(config.port))
            self.isRunning = true
            lprServerLogger.info("LPRServer '\(config.printerName)' listening on \(config.bindHost):\(boundPort)")
            return boundPort
        } catch is CancellationError {
            try? await group.shutdownGracefully()
            throw CancellationError()
        } catch {
            try? await group.shutdownGracefully()
            throw Self.classifyBindError(error, host: config.bindHost, port: config.port)
        }
    }

    /// Stop listening, close all active client connections, and gracefully shut down NIO.
    ///
    /// Returns once jobs that had arrived completely are delivered.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning || serverChannel != nil || eventLoopGroup != nil else { return }
        isRunning = false

        let channels = Array(activeChannels.values)
        activeChannels.removeAll()
        for ch in channels {
            try? await ch.close()
        }

        if let ch = serverChannel {
            serverChannel = nil
            try? await ch.close()
        }
        if let group = eventLoopGroup {
            eventLoopGroup = nil
            try? await group.shutdownGracefully()
        }
        await deliveries.finishAll()
        boundPort = 0
        lprServerLogger.info("LPRServer stopped")
    }

    // MARK: - Internal Connection Coordination

    /// Track an active client channel for clean shutdown.
    func registerChannel(_ channel: any Channel) {
        activeChannels[ObjectIdentifier(channel)] = channel
    }

    /// Remove a closed client channel from the active set.
    func unregisterChannel(_ channel: any Channel) {
        activeChannels.removeValue(forKey: ObjectIdentifier(channel))
    }

    /// Format an RFC 1179 §5.3 (short) or §5.4 (long) queue status reply using live server state.
    func formatQueueStatus(queue: String, long: Bool) -> String {
        return LPRSessionStateMachine.formatQueueStatus(
            printerName: configuration.printerName,
            queue: queue,
            long: long,
            activeJobCount: connectionsSendingJobs.withLockedValue { $0 }
        )
    }

    /// Enrich a completed ``LPRCompletedRawJob`` with PostScript DSC metadata and invoke `onJobReceived`.
    func deliverJob(_ raw: LPRCompletedRawJob, peerAddress: String) async {
        completedJobCount += 1
        let job = LPRReceivedJob(
            queue: raw.queue,
            dataFileName: raw.dataFileName,
            data: raw.data,
            controlFile: raw.controlFile,
            metadata: PostScriptMetadata.parse(raw.data),
            peerAddress: peerAddress,
            receivedAt: Date()
        )
        lprServerLogger.info(
            "LPR received job '\(job.title)' (\(job.data.count) bytes) on queue '\(job.effectiveQueue)' from \(job.userHostDisplay)"
        )
        if let handler = onJobReceived {
            await handler(job)
        }
    }

    /// Map low-level NIO `IOError` / POSIX `errno` bind failures to structured ``LPRServerError`` cases.
    private static func classifyBindError(_ error: any Error, host: String, port: UInt16) -> LPRServerError {
        if let ioError = error as? IOError {
            // RFC 1179 §3.1 port 515 is in the privileged range (< 1024); classify EACCES/EPERM specifically.
            if (ioError.errnoCode == EACCES || ioError.errnoCode == EPERM) && port > 0 && port < 1024 {
                return .privilegedPortDenied(port: port)
            }
            if ioError.errnoCode == EADDRINUSE {
                return .addressInUse(port: port)
            }
        }
        let desc = "\(error)".lowercased()
        if (desc.contains("permission denied") || desc.contains("eacces") || desc.contains("eperm")) && port > 0 && port < 1024 {
            return .privilegedPortDenied(port: port)
        }
        if desc.contains("address already in use") || desc.contains("eaddrinuse") {
            return .addressInUse(port: port)
        }
        return .bindFailed("\(host):\(port): \(error)")
    }
}

// MARK: - Per-Connection NIO Handler

/// SwiftNIO inbound channel handler bridging TCP byte streams to ``LPRSessionStateMachine``.
///
/// Confined to its assigned NIO `EventLoop` thread; bridges asynchronously to ``LPRServer`` only
/// for channel registration, RFC 1179 §5.3/§5.4 queue status snapshots, and completed job delivery.
///
/// `@unchecked` because SwiftNIO calls it, and it changes its variables, only on the event loop of its channel.
private final class LPRConnectionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let server: LPRServer
    private let channel: any Channel
    private var stateMachine: LPRSessionStateMachine
    private let peerAddress: String
    private let shortfallIdleTimeoutNanoseconds: Int64
    private var shortfallTimer: Scheduled<Void>?
    private let budget: ServerResourceBudget
    /// True while this connection holds a slot of `budget`.
    private var holdsConnectionSlot = false
    /// True while this connection counts in `connectionsSendingJobs`.
    private var countsAsJob = false
    /// Bytes reserved from `budget` for data received on this connection.
    private var reservedBytes = 0
    /// Jobs emitted but not yet handled; their bytes stay reserved until then.
    private var pendingDeliveries: [Task<Void, Never>] = []
    private let connectionIdleTimeoutNanoseconds: Int64
    private var idleTimer: Scheduled<Void>?
    /// True once the client has sent something.
    private var hasReceived = false

    init(
        server: LPRServer,
        configuration: LPRServerConfiguration,
        channel: any Channel,
        budget: ServerResourceBudget
    ) {
        self.budget = budget
        self.connectionIdleTimeoutNanoseconds = Int64((min(configuration.connectionIdleTimeout, 86_400) * 1_000_000_000.0).rounded())
        self.server = server
        self.channel = channel
        self.stateMachine = LPRSessionStateMachine(
            maxControlFileBytes: configuration.maxControlFileBytes,
            maxDataFileBytes: configuration.maxDataFileBytes,
            maxShortfallBytes: configuration.maxShortfallBytes
        )
        self.shortfallIdleTimeoutNanoseconds = Int64((max(0, configuration.shortfallIdleTimeout) * 1_000_000_000.0).rounded())
        if let remote = channel.remoteAddress {
            self.peerAddress = remote.ipAddress ?? remote.description
        } else {
            self.peerAddress = "TCP"
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        guard budget.openConnection(from: peerAddress) else {
            lprServerLogger.warning("LPR refusing \(peerAddress): too many connections")
            context.close(promise: nil)
            return
        }
        holdsConnectionSlot = true
        armIdleTimer()
        let ch = channel
        let srv = server
        Task { await srv.registerChannel(ch) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        cancelShortfallTimer()
        var buf = unwrapInboundIn(data)
        guard holdsConnectionSlot,
              let bytes = buf.readBytes(length: buf.readableBytes), !bytes.isEmpty else { return }
        hasReceived = true
        armIdleTimer()
        guard budget.reserve(bytes.count) else {
            lprServerLogger.warning("LPR closing \(peerAddress): print data of all connections exceeds the memory limit")
            context.close(promise: nil)
            return
        }
        reservedBytes += bytes.count
        let actions = stateMachine.feed(Data(bytes))
        if stateMachine.hasBegunJob, !countsAsJob {
            countsAsJob = true
            server.connectionsSendingJobs.withLockedValue { $0 += 1 }
        }
        execute(actions)
        armShortfallTimerIfNeeded()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        // Remote write half-close (TCP FIN with `allowRemoteHalfClosure = true`):
        // completes RFC 1179 §6.3 0-length streaming jobs (and salvages fixed-length shortfalls)
        // while keeping the return path open for 0x00 ACK.
        if let channelEvent = event as? ChannelEvent, case .inputClosed = channelEvent {
            cancelShortfallTimer()
            let actions = stateMachine.finishEOF()
            execute(actions)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    /// Stop reading while the client does not take the replies.
    ///
    /// Every subcommand gets an answer (RFC 1179 §6), so a client that only sends would otherwise make the answers
    /// pile up here. Nothing is read from it until it takes them, and if it never does, the idle timer closes the
    /// connection.
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.autoRead, value: context.channel.isWritable).whenFailure { _ in }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        cancelShortfallTimer()
        idleTimer?.cancel()
        idleTimer = nil
        guard holdsConnectionSlot else { return }
        holdsConnectionSlot = false
        if countsAsJob {
            countsAsJob = false
            server.connectionsSendingJobs.withLockedValue { $0 -= 1 }
        }
        // A client that finished in order was handled as `.inputClosed`. Here the connection was reset, or this side
        // closed it. Files that arrived completely still print.
        let actions = stateMachine.finishEOF(isCutOff: true)
        execute(actions)
        budget.closeConnection(from: peerAddress)
        let ch = channel
        let srv = server
        let deliveries = pendingDeliveries
        pendingDeliveries = []
        let bytes = reservedBytes
        reservedBytes = 0
        Task { [budget] in
            await srv.unregisterChannel(ch)
            // The job handlers still hold the received data, so return the bytes only afterwards.
            for delivery in deliveries {
                await delivery.value
            }
            budget.release(bytes)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        cancelShortfallTimer()
        lprServerLogger.debug("LPR connection error from \(peerAddress): \(error)")
        context.close(promise: nil)
    }

    /// (Re)start the idle timer that closes a connection without traffic. RFC 1179 defines no
    /// keep-alive, so a peer that vanished would otherwise hold its buffers forever.
    private func armIdleTimer() {
        idleTimer?.cancel()
        guard connectionIdleTimeoutNanoseconds > 0 else { return }
        let ch = channel
        // A Mac sends its first command at once, but may pause for minutes while it prepares a page.
        let limit = hasReceived
            ? connectionIdleTimeoutNanoseconds
            : min(connectionIdleTimeoutNanoseconds, LPRServer.firstCommandTimeout * 1_000_000_000)
        idleTimer = ch.eventLoop.scheduleTask(in: .nanoseconds(limit)) { [weak self] in
            guard let self, ch.isActive else { return }
            lprServerLogger.info("LPR closing idle connection from \(self.peerAddress)")
            ch.close(promise: nil)
        }
    }

    /// Cancel any armed Classic Mac fixed-length shortfall idle timer.
    private func cancelShortfallTimer() {
        shortfallTimer?.cancel()
        shortfallTimer = nil
    }

    /// Arm an EventLoop-confined idle timer when the state machine sees a Classic Mac fixed-length
    /// shortfall ending with a candidate RFC 1179 §6.2/§6.3 `0x00` terminator.
    ///
    /// If the peer transmits more bytes before the deadline, ``channelRead(context:data:)`` cancels
    /// the timer immediately. If the peer remains silent (blocked in `PCFSharedLib68K`
    /// `send_LPRHandshake` `0x4afa` waiting for our `0x00` ACK), firing the timer commits the file
    /// and sends `0x00` ACK so the client can proceed cleanly to send its control file and close.
    private func armShortfallTimerIfNeeded() {
        guard shortfallIdleTimeoutNanoseconds > 0,
              !stateMachine.isClosed,
              stateMachine.isAwaitingShortfallIdleConfirmation else {
            return
        }
        let ch = channel
        shortfallTimer = ch.eventLoop.scheduleTask(in: .nanoseconds(shortfallIdleTimeoutNanoseconds)) { [weak self] in
            guard let self, ch.isActive else { return }
            self.shortfallTimer = nil
            let actions = self.stateMachine.finishShortfallOnIdle()
            guard !actions.isEmpty else { return }
            lprServerLogger.info(
                "LPR Classic Mac fixed-length shortfall idle recovery triggered for \(self.peerAddress); sending 0x00 ACK"
            )
            self.execute(actions)
        }
    }

    /// Execute ordered ``LPRSessionAction`` outputs from the state machine onto the NIO channel.
    private func execute(_ actions: [LPRSessionAction]) {
        var deferCloseForAsyncReply = false
        var shouldClose = false
        var pendingWriteFuture: EventLoopFuture<Void>?

        // All answers to what was read at once go out in one buffer, since a buffer takes far more memory than its byte.
        let replies = actions.compactMap { action -> UInt8? in
            switch action {
            case .sendAck: LPRConstants.ackByte // RFC 1179 §5–§6: single 0x00 octet positive acknowledgment.
            case .sendNak: LPRConstants.nakByte // RFC 1179 §5–§6: single non-zero (0x01) octet error acknowledgment.
            case .sendQueueStatus, .emitJob, .closeConnection: nil
            }
        }
        if !replies.isEmpty, channel.isActive {
            pendingWriteFuture = channel.writeAndFlush(channel.allocator.buffer(bytes: replies))
        }

        for action in actions {
            switch action {
            case .sendAck, .sendNak:
                break // Sent above

            case .sendQueueStatus(let queue, let long, _):
                // RFC 1179 §5.3–§5.4: query actor state asynchronously, write plain-text report, then close.
                deferCloseForAsyncReply = true
                let ch = self.channel
                let srv = self.server
                Task {
                    let text = await srv.formatQueueStatus(queue: queue, long: long)
                    ch.eventLoop.execute {
                        guard ch.isActive else { return }
                        var buf = ch.allocator.buffer(capacity: text.utf8.count)
                        buf.writeString(text)
                        ch.writeAndFlush(buf).whenComplete { _ in
                            ch.close(promise: nil)
                        }
                    }
                }

            case .emitJob(let rawJob):
                let srv = self.server
                let peer = self.peerAddress
                // The jobs of one connection print in the order in which they were sent.
                let previous = pendingDeliveries.last
                pendingDeliveries.append(srv.deliveries.start {
                    await previous?.value
                    await srv.deliverJob(rawJob, peerAddress: peer)
                })

            case .closeConnection:
                shouldClose = true
            }
        }

        // Wait for any final ACK/NAK write to flush to the kernel socket buffer before closing.
        if shouldClose && !deferCloseForAsyncReply && channel.isActive {
            let ch = channel
            if let writeFuture = pendingWriteFuture {
                writeFuture.whenComplete { _ in
                    ch.close(promise: nil)
                }
            } else {
                ch.close(promise: nil)
            }
        }
    }
}

#endif // !os(WASI)
