// RetroTLSBridgeServer.swift
// RetroProxy
//
// Built-in client-mode mini `stunnel` bridging plaintext Classic Mac TCP clients
// (Eudora, Claris Emailer, Outlook Express, Ircle, MT-NewsWatcher) to modern TLS
// 1.2/1.3 (RFC 8446) servers:
// - Implicit TLS (RFC 8314 §3 / RFC 8143): IRC :6697, IMAPS :993, POP3S :995,
//   SMTPS :465, NNTPS :563
// - Explicit STARTTLS upgrades driven by STARTTLSStateMachine with bounded
//   handshake deadlines: SMTP (RFC 3207), IMAP (RFC 2595 §3 / RFC 3501 §6.2.1),
//   and POP3 (RFC 2595 §4 / RFC 1939).

#if !os(WASI)
public import Foundation
import Logging
import HybridCrypto
import Utilities
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let tlsBridgeLogger = Logger(label: "com.codebutler.aftertalk.retroproxy.tls")

/// Actor-isolated SwiftNIO multi-port TCP-to-TLS bridge managing one listening socket
/// per enabled ``TLSBridgeForwardRule``.
///
/// For each accepted plaintext Classic Mac TCP connection:
/// - Client reads are paused (`ChannelOptions.autoRead = false`) until the upstream
///   TLS handshake (and any explicit ``STARTTLSProtocol`` exchange) completes so early
///   client bytes are never dropped or sent in cleartext.
/// - In implicit TLS mode (``STARTTLSProtocol/none``), `NIOSSLClientHandler` is attached
///   at TCP connect with RFC 6066 §3 SNI (skipping IP literals).
/// - In STARTTLS mode (`.smtp`, `.imap`, `.pop3`), ``UpstreamSTARTTLSHandler`` runs
///   ``STARTTLSStateMachine`` under a strict deadline (`startTLSTimeoutSeconds`),
///   dynamically inserts `NIOSSLClientHandler` at pipeline position `.first` on upgrade,
///   replays the saved server greeting to the plaintext Classic client, and activates
///   backpressure-aware bidirectional piping via ``ProxyByteRelayHandler``.
public actor RetroTLSBridgeServer {
    /// Shared thread-safe ring buffer recording TLS bridge session opens, closes, and errors.
    public nonisolated let logBuffer: RetroProxyLogBuffer
    /// Maximum seconds allowed for a plaintext STARTTLS negotiation + TLS upgrade before
    /// timing out and tearing down both ends of the bridge.
    public nonisolated let startTLSTimeoutSeconds: Int

    /// Bounds the clients served at once, as in ``RetroHTTPProxyServer``.
    fileprivate nonisolated let connectionLimiter: ConnectionLimiter
    /// A bridged connection without traffic for this long is closed. Mail clients that wait for new mail speak at
    /// least every 29 minutes (RFC 2177 §3).
    fileprivate nonisolated let idleTimeout: TimeAmount

    private var group: MultiThreadedEventLoopGroup?
    private var listeners: [UUID: (rule: TLSBridgeForwardRule, channel: any Channel, boundPort: UInt16)] = [:]
    private var activeSessions: Int = 0
    private var totalSessions: UInt64 = 0
    private var totalBytesTransferred: UInt64 = 0

    /// Creates a new ``RetroTLSBridgeServer`` writing session events to `logBuffer`.
    public init(
        logBuffer: RetroProxyLogBuffer = RetroProxyLogBuffer(),
        startTLSTimeoutSeconds: Int = 15
    ) {
        self.init(
            logBuffer: logBuffer,
            startTLSTimeoutSeconds: startTLSTimeoutSeconds,
            clientConnections: RetroProxyDefaults.maxClientConnections
        )
    }

    init(
        logBuffer: RetroProxyLogBuffer = RetroProxyLogBuffer(),
        startTLSTimeoutSeconds: Int = 15,
        clientConnections: Int,
        idleTimeout: TimeAmount = .minutes(30)
    ) {
        self.connectionLimiter = ConnectionLimiter(limit: clientConnections)
        self.idleTimeout = idleTimeout
        self.logBuffer = logBuffer
        self.startTLSTimeoutSeconds = max(1, startTLSTimeoutSeconds)
    }

    /// `true` while at least one local forwarding listener is bound and accepting connections.
    public var isRunning: Bool {
        !listeners.isEmpty
    }

    /// Returns a point-in-time ``RetroTLSBridgeStats`` snapshot of listeners, sessions, and bytes.
    public func stats() -> RetroTLSBridgeStats {
        RetroTLSBridgeStats(
            activeListeners: listeners.count,
            activeSessions: activeSessions,
            totalSessions: totalSessions,
            totalBytesTransferred: totalBytesTransferred
        )
    }

    /// Returns a mapping from each active rule's `id` to its actual bound local TCP port
    /// (especially useful when rules bind ephemeral port `0` in loopback tests).
    public func boundPorts() -> [UUID: UInt16] {
        var result: [UUID: UInt16] = [:]
        for (id, entry) in listeners {
            result[id] = entry.boundPort
        }
        return result
    }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Binds local TCP listeners for all enabled `rules` and returns `[rule.id: boundLocalPort]`.
    /// If any listener fails to bind (e.g. `EADDRINUSE`), all previously bound listeners in
    /// the batch are torn down atomically before rethrowing.
    @discardableResult
    public func start(rules: [TLSBridgeForwardRule]) async throws -> [UUID: UInt16] {
        guard listeners.isEmpty, group == nil, !isStarting else {
            throw RetroProxyServerError.alreadyRunning
        }

        let enabledRules = rules.filter(\.enabled)
        guard !enabledRules.isEmpty else {
            return [:]
        }

        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        // Belongs to this start until every listener is open: SwiftNIO never finishes a bind whose
        // event loops are shut down in the meantime, so `stop()` must not see it before.
        let elg = MultiThreadedEventLoopGroup(numberOfThreads: max(2, min(4, System.coreCount)))

        let bridgeRef = self
        var opened: [UUID: (rule: TLSBridgeForwardRule, channel: any Channel, boundPort: UInt16)] = [:]

        do {
            for rule in enabledRules {
                let bootstrap = ServerBootstrap(group: elg)
                    .serverChannelOption(ChannelOptions.backlog, value: 128)
                    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    // Hold client reads until upstream TLS/STARTTLS setup finishes.
                    .childChannelOption(ChannelOptions.autoRead, value: false)
                    .childChannelInitializer { clientChannel in
                        clientChannel.pipeline.addHandler(
                            TLSBridgeClientAcceptHandler(
                                rule: rule,
                                bridge: bridgeRef,
                                eventLoopGroup: elg
                            )
                        )
                    }

                let ch = try await bootstrap.bind(host: rule.localHost, port: Int(rule.localPort)).get()
                guard lifecycleGeneration == gen else {
                    throw CancellationError()
                }
                let actualPort = UInt16(ch.localAddress?.port ?? Int(rule.localPort))
                opened[rule.id] = (rule: rule, channel: ch, boundPort: actualPort)
                tlsBridgeLogger.info("TLS Bridge [\(rule.name)] listening on \(rule.localHost):\(actualPort) -> \(rule.remoteHost):\(rule.remotePort) (\(rule.startTLS.displayLabel))")
            }
            group = elg
            listeners = opened
            return opened.mapValues(\.boundPort)
        } catch {
            // Also closes the listeners that did open.
            try? await elg.shutdownGracefully()
            throw error
        }
    }

    /// Closes all active forwarding listeners and shuts down the SwiftNIO event loop group.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        let active = listeners
        listeners.removeAll()
        for (_, entry) in active {
            try? await entry.channel.close().get()
        }
        if let elg = group {
            group = nil
            try? await elg.shutdownGracefully()
        }
        activeSessions = 0
    }

    // MARK: - Session Accounting

    fileprivate func sessionOpened() {
        activeSessions += 1
        totalSessions &+= 1
    }

    fileprivate func sessionClosed() {
        activeSessions = max(0, activeSessions - 1)
    }

    fileprivate func addTransferredBytes(_ count: UInt64) {
        totalBytesTransferred &+= count
    }

    // MARK: - SNI Helper

    /// Returns a valid TLS Server Name Indication (SNI) DNS hostname per RFC 6066 §3,
    /// or `nil` when `host` is an IPv4/IPv6 literal (RFC 6066 §3 forbids IP literals in
    /// SNI `HostName`, and `NIOSSLClientHandler` rejects them).
    public static func sniHostname(for host: String) -> String? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var addr4 = in_addr()
        if inet_pton(AF_INET, trimmed, &addr4) == 1 {
            return nil
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, trimmed, &addr6) == 1 {
            return nil
        }
        return trimmed
    }
}

// MARK: - Incoming Plaintext Client Handler

/// Per-accepted-client SwiftNIO handler dialing the configured upstream TLS server
/// (either implicitly or via ``UpstreamSTARTTLSHandler``) before replacing itself
/// with a ``ProxyByteRelayHandler``.
private final class TLSBridgeClientAcceptHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let rule: TLSBridgeForwardRule
    private let bridge: RetroTLSBridgeServer
    private let eventLoopGroup: any EventLoopGroup

    init(rule: TLSBridgeForwardRule, bridge: RetroTLSBridgeServer, eventLoopGroup: any EventLoopGroup) {
        self.rule = rule
        self.bridge = bridge
        self.eventLoopGroup = eventLoopGroup
    }

    func channelActive(context: ChannelHandlerContext) {
        let clientChannel = context.channel
        let clientAddr = clientChannel.remoteAddress?.ipAddress ?? clientChannel.remoteAddress?.description ?? "unknown"
        let rule = self.rule
        let bridge = self.bridge
        let elg = self.eventLoopGroup

        // The bridge sends whatever it gets to a configured server, so it serves the local network only.
        let isLocal = clientChannel.remoteAddress.map(ProxyAddressRules.isLocalClient) ?? true
        guard isLocal, bridge.connectionLimiter.acquire() else {
            bridge.logBuffer.append(
                kind: .tlsBridge,
                clientAddress: clientAddr,
                summary: "\(rule.name) (:\(rule.localPort) -> \(rule.remoteEndpoint))",
                status: isLocal ? "Too many open connections" : "Client not on a local network",
                isError: true
            )
            context.close(promise: nil)
            return
        }
        clientChannel.closeFuture.whenComplete { _ in bridge.connectionLimiter.release() }

        let sslContext: NIOSSLContext
        do {
            var tlsConfig = TLSConfiguration.makeHybridClientConfiguration()
            if rule.allowInsecureTLS {
                tlsConfig.certificateVerification = .none
            }
            sslContext = try NIOSSLContext(configuration: tlsConfig)
        } catch {
            bridge.logBuffer.append(
                kind: .tlsBridge,
                clientAddress: clientAddr,
                summary: "\(rule.name) (:\(rule.localPort) -> \(rule.remoteEndpoint))",
                status: "TLS config error",
                isError: true
            )
            clientChannel.close(promise: nil)
            return
        }

        let sniHost = RetroTLSBridgeServer.sniHostname(for: rule.remoteHost)
        let sessionTracker = BridgeSessionTracker(
            rule: rule,
            clientAddress: clientAddr,
            bridge: bridge
        )

        if rule.startTLS == .none {
            // Implicit TLS (RFC 8314 §3 / RFC 8143): wrap the upstream channel in NIOSSL
            // immediately upon TCP connect.
            let bootstrap = ClientBootstrap(group: elg)
                .connectTimeout(.seconds(20))
                .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .channelInitializer { upstreamChannel in
                    upstreamChannel.eventLoop.makeCompletedFuture {
                        let sslHandler = try NIOSSLClientHandler(
                            context: sslContext,
                            serverHostname: sniHost
                        )
                        try upstreamChannel.pipeline.syncOperations.addHandlers([
                            sslHandler, TLSHandshakeObserver(tracker: sessionTracker, status: "TLS Connected"),
                        ])
                    }
                }

            bootstrap.connect(host: rule.remoteHost, port: Int(rule.remotePort)).whenComplete { result in
                switch result {
                case .success(let upstreamChannel):
                    Self.wireBidirectionalPipe(
                        clientChannel: clientChannel,
                        acceptHandler: self,
                        upstreamChannel: upstreamChannel,
                        initialGreetingForClient: nil,
                        idleTimeout: bridge.idleTimeout,
                        tracker: sessionTracker
                    )
                case .failure(let error):
                    bridge.logBuffer.append(
                        kind: .tlsBridge,
                        clientAddress: clientAddr,
                        summary: "\(rule.name) (:\(rule.localPort) -> \(rule.remoteEndpoint))",
                        status: "Connect failed: \(error.localizedDescription)",
                        isError: true
                    )
                    clientChannel.close(promise: nil)
                }
            }
        } else {
            // Explicit STARTTLS (RFC 3207 / RFC 2595): connect plaintext, drive the
            // protocol-specific upgrade handshake under a strict deadline, insert
            // NIOSSLClientHandler at `.first`, and replay the initial server greeting.
            let handshakeHandler = UpstreamSTARTTLSHandler(
                rule: rule,
                sslContext: sslContext,
                sniHost: sniHost,
                timeoutSeconds: bridge.startTLSTimeoutSeconds,
                onUpgraded: { upstreamChannel, greeting in
                    // Added before the server can answer the handshake: this runs on the channel's event loop.
                    do {
                        try upstreamChannel.pipeline.syncOperations.addHandler(TLSHandshakeObserver(
                            tracker: sessionTracker, status: "\(rule.startTLS.shortLabel) Connected"
                        ))
                    } catch {
                        sessionTracker.markFailed(error)
                        upstreamChannel.close(promise: nil)
                        clientChannel.close(promise: nil)
                        return
                    }
                    Self.wireBidirectionalPipe(
                        clientChannel: clientChannel,
                        acceptHandler: self,
                        upstreamChannel: upstreamChannel,
                        initialGreetingForClient: greeting,
                        idleTimeout: bridge.idleTimeout,
                        tracker: sessionTracker
                    )
                },
                onFailed: { error in
                    bridge.logBuffer.append(
                        kind: .tlsBridge,
                        clientAddress: clientAddr,
                        summary: "\(rule.name) (:\(rule.localPort) -> \(rule.remoteEndpoint))",
                        status: "STARTTLS failed: \(error.localizedDescription)",
                        isError: true
                    )
                    clientChannel.close(promise: nil)
                }
            )

            let bootstrap = ClientBootstrap(group: elg)
                .connectTimeout(.seconds(20))
                .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .channelInitializer { upstreamChannel in
                    upstreamChannel.pipeline.addHandler(handshakeHandler)
                }

            bootstrap.connect(host: rule.remoteHost, port: Int(rule.remotePort)).whenFailure { error in
                bridge.logBuffer.append(
                    kind: .tlsBridge,
                    clientAddress: clientAddr,
                    summary: "\(rule.name) (:\(rule.localPort) -> \(rule.remoteEndpoint))",
                    status: "Connect failed: \(error.localizedDescription)",
                    isError: true
                )
                clientChannel.close(promise: nil)
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }

    /// Replaces `acceptHandler` with bidirectional ``ProxyByteRelayHandler`` instances,
    /// optionally writes the saved STARTTLS greeting to the Classic client, and re-enables
    /// `ChannelOptions.autoRead` on the client channel.
    private static func wireBidirectionalPipe(
        clientChannel: any Channel,
        acceptHandler: TLSBridgeClientAcceptHandler,
        upstreamChannel: any Channel,
        initialGreetingForClient: Data?,
        idleTimeout: TimeAmount,
        tracker: BridgeSessionTracker
    ) {
        let clientToUpstream = ProxyByteRelayHandler(
            peer: upstreamChannel,
            onBytes: { tracker.addBytes($0) },
            onClose: { tracker.markClosed() }
        )
        let upstreamToClient = ProxyByteRelayHandler(
            peer: clientChannel,
            onBytes: { tracker.addBytes($0) },
            onClose: { tracker.markClosed() }
        )

        upstreamChannel.pipeline.addHandler(upstreamToClient).whenComplete { upResult in
            guard case .success = upResult else {
                upstreamChannel.close(promise: nil)
                clientChannel.close(promise: nil)
                tracker.markClosed()
                return
            }

            clientChannel.pipeline.removeHandler(acceptHandler).flatMap {
                clientChannel.eventLoop.makeCompletedFuture {
                    try clientChannel.pipeline.syncOperations.addHandlers([
                        IdleStateHandler(allTimeout: idleTimeout),
                        clientToUpstream,
                    ])
                }
            }.whenComplete { clientResult in
                guard case .success = clientResult else {
                    upstreamChannel.close(promise: nil)
                    clientChannel.close(promise: nil)
                    tracker.markClosed()
                    return
                }

                // Replay the saved plaintext banner (e.g. SMTP `220`, IMAP `* OK`, POP3 `+OK`)
                // so the Classic Mac mail client begins its normal session inside TLS.
                if let greeting = initialGreetingForClient, !greeting.isEmpty {
                    var buf = clientChannel.allocator.buffer(capacity: greeting.count)
                    buf.writeBytes(greeting)
                    clientChannel.writeAndFlush(buf, promise: nil)
                }
                _ = clientChannel.setOption(ChannelOptions.autoRead, value: true)
            }
        }
    }
}

// MARK: - Upstream STARTTLS Handshake Handler

/// Temporary SwiftNIO handler attached to a freshly opened plaintext upstream socket to
/// drive ``STARTTLSStateMachine`` (SMTP RFC 3207, IMAP/POP3 RFC 2595) under a strict
/// handshake deadline, remove itself upon completion, and insert `NIOSSLClientHandler`
/// at `.first` to initiate TLS 1.2/1.3.
private final class UpstreamSTARTTLSHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let rule: TLSBridgeForwardRule
    private let sslContext: NIOSSLContext
    private let sniHost: String?
    private let timeoutSeconds: Int
    private let onUpgraded: @Sendable (any Channel, Data) -> Void
    private let onFailed: @Sendable (any Error) -> Void
    private var stateMachine: STARTTLSStateMachine
    private var deadlineTask: Scheduled<Void>?
    private var finished = false

    init(
        rule: TLSBridgeForwardRule,
        sslContext: NIOSSLContext,
        sniHost: String?,
        timeoutSeconds: Int = 15,
        onUpgraded: @escaping @Sendable (any Channel, Data) -> Void,
        onFailed: @escaping @Sendable (any Error) -> Void
    ) {
        self.rule = rule
        self.sslContext = sslContext
        self.sniHost = sniHost
        self.timeoutSeconds = max(1, timeoutSeconds)
        self.onUpgraded = onUpgraded
        self.onFailed = onFailed
        self.stateMachine = STARTTLSStateMachine(protocol: rule.startTLS)
    }

    func channelActive(context: ChannelHandlerContext) {
        // Enforce a bounded deadline covering the entire STARTTLS plaintext negotiation
        // (banner + EHLO/CAPABILITY/STLS + TLS pipeline upgrade) so silent/stalled upstream
        // servers never leave both client and upstream sockets wedged with autoRead=false.
        let ch = context.channel
        deadlineTask = context.eventLoop.scheduleTask(in: .seconds(Int64(timeoutSeconds))) { [weak self] in
            guard let self, !self.finished else { return }
            self.finished = true
            self.deadlineTask = nil
            ch.close(promise: nil)
            self.onFailed(RetroProxyServerError.upstreamTimeout)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !finished else { return }
        var buf = unwrapInboundIn(data)
        guard let bytes = buf.readBytes(length: buf.readableBytes), !bytes.isEmpty else { return }

        do {
            let actions = try stateMachine.receiveUpstreamBytes(Data(bytes))
            for action in actions {
                switch action {
                case .waitForMoreData:
                    break
                case .sendToUpstream(let cmd):
                    var out = context.channel.allocator.buffer(capacity: cmd.count)
                    out.writeBytes(cmd)
                    context.writeAndFlush(wrapOutboundOut(out), promise: nil)
                case .upgradeToTLS(let greeting):
                    finished = true
                    cancelDeadline()
                    let channel = context.channel
                    let sslCtx = self.sslContext
                    let sni = self.sniHost
                    let onUpgraded = self.onUpgraded
                    let onFailed = self.onFailed
                    // Remove this plaintext handler first, then install NIOSSLClientHandler
                    // at position `.first` on the channel's EventLoop so TLS ClientHello is
                    // sent immediately on the active socket.
                    channel.pipeline.removeHandler(self).flatMap {
                        channel.eventLoop.makeCompletedFuture {
                            let sslHandler = try NIOSSLClientHandler(
                                context: sslCtx,
                                serverHostname: sni
                            )
                            try channel.pipeline.syncOperations.addHandler(sslHandler, position: .first)
                        }
                    }.whenComplete { result in
                        switch result {
                        case .success:
                            onUpgraded(channel, greeting)
                        case .failure(let error):
                            channel.close(promise: nil)
                            onFailed(error)
                        }
                    }
                    return
                }
            }
        } catch {
            failOnce(error, context: context)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        cancelDeadline()
        if !finished {
            failOnce(
                RetroProxyServerError.upstreamConnectionFailed("Upstream closed during \(rule.startTLS.displayLabel)"),
                context: context
            )
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        failOnce(error, context: context)
    }

    private func cancelDeadline() {
        deadlineTask?.cancel()
        deadlineTask = nil
    }

    private func failOnce(_ error: any Error, context: ChannelHandlerContext) {
        cancelDeadline()
        guard !finished else { return }
        finished = true
        context.close(promise: nil)
        onFailed(error)
    }
}

// MARK: - TLS Handshake Observer

/// Logs whether the TLS handshake with the server worked. TCP connects before it, so a connection alone does not
/// show that the server's certificate was accepted.
private final class TLSHandshakeObserver: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let tracker: BridgeSessionTracker
    private let status: String

    init(tracker: BridgeSessionTracker, status: String) {
        self.tracker = tracker
        self.status = status
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted? = event as? TLSUserEvent { tracker.markOpened(status: status) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        tracker.markFailed(error)
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        tracker.markFailed(nil)
        context.fireChannelInactive()
    }
}

// MARK: - Session Lifecycle Tracker

/// Thread-safe one-shot session accounting helper ensuring each bridged TCP connection
/// logs exactly one open and one close entry, or one failure, even when both peer channels tear down simultaneously.
private final class BridgeSessionTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let rule: TLSBridgeForwardRule
    private let clientAddress: String
    private let bridge: RetroTLSBridgeServer
    private var opened = false
    private var closed = false
    private var bytes: UInt64 = 0

    init(rule: TLSBridgeForwardRule, clientAddress: String, bridge: RetroTLSBridgeServer) {
        self.rule = rule
        self.clientAddress = clientAddress
        self.bridge = bridge
    }

    func markOpened(status: String) {
        lock.lock()
        guard !opened && !closed else { lock.unlock(); return }
        opened = true
        lock.unlock()

        let b = bridge
        Task { await b.sessionOpened() }
        b.logBuffer.append(
            kind: .tlsBridge,
            clientAddress: clientAddress,
            summary: "\(rule.name) (:\(rule.localPort) -> \(rule.remoteEndpoint))",
            status: status,
            bytesTransferred: 0
        )
    }

    func addBytes(_ count: UInt64) {
        lock.lock()
        bytes &+= count
        lock.unlock()
        let b = bridge
        Task { await b.addTransferredBytes(count) }
    }

    /// Logs why the TLS handshake failed. Does nothing once the session has opened.
    ///
    /// - Parameter error: What went wrong, or `nil` if the connection just ended.
    func markFailed(_ error: (any Error)?) {
        lock.lock()
        guard !opened && !closed else { lock.unlock(); return }
        closed = true
        lock.unlock()

        let reason: String
        if let error {
            // BoringSSL has no text of its own for this most common cause.
            let detail = String(describing: error)
            reason = detail.contains("CERTIFICATE_VERIFY_FAILED") || error is NIOSSLExtraError
                ? "The server's certificate is not trusted (\(detail))" : detail
        } else {
            reason = "Connection closed during the handshake"
        }
        bridge.logBuffer.append(
            kind: .tlsBridge,
            clientAddress: clientAddress,
            summary: "\(rule.name) (:\(rule.localPort) -> \(rule.remoteEndpoint))",
            status: "TLS failed: \(reason)",
            isError: true
        )
    }

    func markClosed() {
        lock.lock()
        guard opened && !closed else { lock.unlock(); return }
        closed = true
        let total = bytes
        lock.unlock()

        let b = bridge
        Task { await b.sessionClosed() }
        b.logBuffer.append(
            kind: .tlsBridge,
            clientAddress: clientAddress,
            summary: "\(rule.name) (:\(rule.localPort) -> \(rule.remoteEndpoint))",
            status: "Closed",
            bytesTransferred: total
        )
    }
}

#endif
