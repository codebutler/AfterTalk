// RetroTLSBridgeServer.swift
// RetroProxy
//
// Built-in mini `stunnel` for Classic Mac internet apps (Eudora, Claris Emailer,
// Outlook Express, Ircle, NewsWatcher). Listens on configurable local plaintext
// TCP ports and tunnels them to modern TLS 1.2/1.3 endpoints, supporting both
// implicit TLS (IRC :6697, IMAPS :993, POP3S :995, SMTPS :465, NNTPS :563) and
// explicit STARTTLS upgrades (SMTP, IMAP, POP3).

import Foundation
import Logging
#if !os(WASI)
import NIOCore
import NIOPosix
import NIOSSL
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#endif

private let tlsBridgeLogger = Logger(label: "com.codebutler.aftertalk.retroproxy.tls")

#if !os(WASI)

public actor RetroTLSBridgeServer {
    public nonisolated let logBuffer: RetroProxyLogBuffer

    private var group: MultiThreadedEventLoopGroup?
    private var listeners: [UUID: (rule: TLSBridgeForwardRule, channel: Channel, boundPort: UInt16)] = [:]
    private var activeSessions: Int = 0
    private var totalSessions: UInt64 = 0
    private var totalBytesTransferred: UInt64 = 0

    public init(logBuffer: RetroProxyLogBuffer = RetroProxyLogBuffer()) {
        self.logBuffer = logBuffer
    }

    public var isRunning: Bool {
        !listeners.isEmpty
    }

    public func stats() -> RetroTLSBridgeStats {
        RetroTLSBridgeStats(
            activeListeners: listeners.count,
            activeSessions: activeSessions,
            totalSessions: totalSessions,
            totalBytesTransferred: totalBytesTransferred
        )
    }

    public func boundPorts() -> [UUID: UInt16] {
        var result: [UUID: UInt16] = [:]
        for (id, entry) in listeners {
            result[id] = entry.boundPort
        }
        return result
    }

    /// Starts TCP listeners for all enabled rules. Returns `[rule.id: boundLocalPort]`.
    @discardableResult
    public func start(rules: [TLSBridgeForwardRule]) async throws -> [UUID: UInt16] {
        guard listeners.isEmpty else {
            throw RetroProxyServerError.alreadyRunning
        }

        let enabledRules = rules.filter(\.enabled)
        guard !enabledRules.isEmpty else {
            return [:]
        }

        let elg = MultiThreadedEventLoopGroup(numberOfThreads: max(2, min(4, System.coreCount)))
        self.group = elg

        let bridgeRef = self
        var bound: [UUID: UInt16] = [:]

        do {
            for rule in enabledRules {
                let bootstrap = ServerBootstrap(group: elg)
                    .serverChannelOption(ChannelOptions.backlog, value: 128)
                    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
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
                let actualPort = UInt16(ch.localAddress?.port ?? Int(rule.localPort))
                listeners[rule.id] = (rule: rule, channel: ch, boundPort: actualPort)
                bound[rule.id] = actualPort
                tlsBridgeLogger.info("TLS Bridge [\(rule.name)] listening on \(rule.localHost):\(actualPort) -> \(rule.remoteHost):\(rule.remotePort) (\(rule.startTLS.displayLabel))")
            }
            return bound
        } catch {
            await stop()
            throw error
        }
    }

    public func stop() async {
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

    /// RFC 6066 forbids IP address literals in the TLS SNI extension, and NIOSSL rejects them.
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

private final class TLSBridgeClientAcceptHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let rule: TLSBridgeForwardRule
    private let bridge: RetroTLSBridgeServer
    private let eventLoopGroup: EventLoopGroup

    init(rule: TLSBridgeForwardRule, bridge: RetroTLSBridgeServer, eventLoopGroup: EventLoopGroup) {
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

        let sslContext: NIOSSLContext
        do {
            var tlsConfig = TLSConfiguration.makeClientConfiguration()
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
            // Implicit TLS: attach NIOSSLClientHandler immediately at connect
            let bootstrap = ClientBootstrap(group: elg)
                .connectTimeout(.seconds(20))
                .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .channelInitializer { upstreamChannel in
                    upstreamChannel.eventLoop.makeCompletedFuture {
                        let sslHandler = try NIOSSLClientHandler(
                            context: sslContext,
                            serverHostname: sniHost
                        )
                        try upstreamChannel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                }

            bootstrap.connect(host: rule.remoteHost, port: Int(rule.remotePort)).whenComplete { result in
                switch result {
                case .success(let upstreamChannel):
                    sessionTracker.markOpened(status: "TLS Connected")
                    Self.wireBidirectionalPipe(
                        clientChannel: clientChannel,
                        acceptHandler: self,
                        upstreamChannel: upstreamChannel,
                        initialGreetingForClient: nil,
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
            // Explicit STARTTLS: connect plaintext, negotiate SMTP/IMAP/POP3 STARTTLS,
            // then insert NIOSSLClientHandler at position .first and replay initial greeting.
            let handshakeHandler = UpstreamSTARTTLSHandler(
                rule: rule,
                sslContext: sslContext,
                sniHost: sniHost,
                onUpgraded: { upstreamChannel, greeting in
                    sessionTracker.markOpened(status: "\(rule.startTLS.shortLabel) Connected")
                    Self.wireBidirectionalPipe(
                        clientChannel: clientChannel,
                        acceptHandler: self,
                        upstreamChannel: upstreamChannel,
                        initialGreetingForClient: greeting,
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

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private static func wireBidirectionalPipe(
        clientChannel: Channel,
        acceptHandler: TLSBridgeClientAcceptHandler,
        upstreamChannel: Channel,
        initialGreetingForClient: Data?,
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
                clientChannel.pipeline.addHandler(clientToUpstream)
            }.whenComplete { clientResult in
                guard case .success = clientResult else {
                    upstreamChannel.close(promise: nil)
                    clientChannel.close(promise: nil)
                    tracker.markClosed()
                    return
                }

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

private final class UpstreamSTARTTLSHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let rule: TLSBridgeForwardRule
    private let sslContext: NIOSSLContext
    private let sniHost: String?
    private let onUpgraded: @Sendable (Channel, Data) -> Void
    private let onFailed: @Sendable (Error) -> Void
    private var stateMachine: STARTTLSStateMachine
    private var finished = false

    init(
        rule: TLSBridgeForwardRule,
        sslContext: NIOSSLContext,
        sniHost: String?,
        onUpgraded: @escaping @Sendable (Channel, Data) -> Void,
        onFailed: @escaping @Sendable (Error) -> Void
    ) {
        self.rule = rule
        self.sslContext = sslContext
        self.sniHost = sniHost
        self.onUpgraded = onUpgraded
        self.onFailed = onFailed
        self.stateMachine = STARTTLSStateMachine(protocol: rule.startTLS)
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
                    let channel = context.channel
                    let sslCtx = self.sslContext
                    let sni = self.sniHost
                    let onUpgraded = self.onUpgraded
                    let onFailed = self.onFailed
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
        if !finished {
            failOnce(
                RetroProxyServerError.upstreamConnectionFailed("Upstream closed during \(rule.startTLS.displayLabel)"),
                context: context
            )
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        failOnce(error, context: context)
    }

    private func failOnce(_ error: Error, context: ChannelHandlerContext) {
        guard !finished else { return }
        finished = true
        context.close(promise: nil)
        onFailed(error)
    }
}

// MARK: - Session Lifecycle Tracker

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
        guard !opened else { lock.unlock(); return }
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
