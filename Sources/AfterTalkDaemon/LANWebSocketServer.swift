// LANWebSocketServer.swift
// AfterTalkDaemon
//
// Phase 4: Optional local LAN HTTP/HTTPS + RFC 6455 WebSocket (`/ws`) fallback server plus
// fingerprint-pinned client connectors.
//
// Specifications cited:
// - RFC 6455: The WebSocket Protocol (binary frames carrying Plane 1 CBOR 0x01
//   and Plane 2 Binary Tunnel 0x02 identically to the WebRTC "admin" DataChannel)
// - RFC 9110 / RFC 9112: HTTP/1.1 semantics & streaming request/response bodies
// - RFC 8446 / RFC 5280: TLS 1.3 / X.509 v3 self-signed certificate pinning via
//   SHA-256 certificate digest verification
//
// Concurrency safety:
// - 100% non-blocking SwiftNIO EventLoop I/O (NIOPosix, NIOHTTP1, NIOWebSocket,
//   NIOSSL) with zero blocking POSIX calls on Swift's cooperative thread pool.

#if !os(WASI)

public import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Crypto
import HybridCrypto
@preconcurrency import NIOCore
@preconcurrency import NIOPosix
@preconcurrency import NIOHTTP1
@preconcurrency import NIOWebSocket
import NIOSSL
public import AppleTalkP2P

// MARK: - Bound LAN Server Info

/// Runtime metadata for an active ``LANWebSocketServer`` listener.
public struct LANFallbackServerInfo: Codable, Equatable, Sendable {
    public let bindHost: String
    public let port: UInt16
    public let tlsEnabled: Bool
    public let tlsMode: RemoteTLSMode
    public let tlsSHA256Fingerprint: String?
    public let tlsShortFingerprint: String?
    public let httpBaseURL: String
    public let webSocketURL: String

    enum CodingKeys: String, CodingKey {
        case bindHost = "bind_host"
        case port
        case tlsEnabled = "tls_enabled"
        case tlsMode = "tls_mode"
        case tlsSHA256Fingerprint = "tls_sha256_fingerprint"
        case tlsShortFingerprint = "tls_short_fingerprint"
        case httpBaseURL = "http_base_url"
        case webSocketURL = "websocket_url"
    }
}

// MARK: - LAN WebSocket & Streaming HTTP Fallback Server

/// Optional LAN HTTPS/WSS fallback server exposing:
/// - `GET /ws`: RFC 6455 WebSocket running the **exact same** Plane 1 CBOR (`0x01`)
///   and Plane 2 Binary Tunnel (`0x02`) protocol as the WebRTC `"admin"` DataChannel.
/// - `GET /healthz`: Lightweight JSON daemon health & TLS fingerprint summary.
/// - `GET /` & `GET /admin/...`: Optional static Browser Admin GUI assets.
public actor LANWebSocketServer {
    public typealias TunnelOpenHandler = LocalAdminControlServer.TunnelOpenHandler

    private let dispatcher: RemoteAdminDispatcher
    private let daemonIdentity: NodeIdentity
    private let config: RemoteLANFallbackConfig
    private let tlsDirectory: URL?
    private let adminAssetsDirectory: URL?
    private let onOpenTunnelChannel: TunnelOpenHandler?

    private var group: MultiThreadedEventLoopGroup?
    private var connections = AdminConnectionTracker()
    private var serverChannel: (any Channel)?
    public private(set) var serverInfo: LANFallbackServerInfo?

    public init(
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        config: RemoteLANFallbackConfig,
        tlsDirectory: URL? = nil,
        adminAssetsDirectory: URL? = nil,
        onOpenTunnelChannel: TunnelOpenHandler? = nil
    ) {
        self.dispatcher = dispatcher
        self.daemonIdentity = daemonIdentity
        self.config = config
        self.tlsDirectory = tlsDirectory
        self.adminAssetsDirectory = adminAssetsDirectory
        self.onOpenTunnelChannel = onOpenTunnelChannel
    }

    /// Starts the LAN HTTP/HTTPS + WS/WSS server and returns its bound listener metadata.
    public func start() async throws -> LANFallbackServerInfo {
        if let existing = serverInfo { return existing }

        let daemonCfg = await dispatcher.currentConfig()
        let (sslContext, tlsSHA256, tlsShort) = try buildServerSSLContext(hostName: daemonCfg.hostName)

        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let disp = dispatcher
        let identity = daemonIdentity
        let openHandler = onOpenTunnelChannel
        let assetsDir = config.serveBrowserAdminGUI ? adminAssetsDirectory : nil
        let capturedSHA256 = tlsSHA256
        let tracker = AdminConnectionTracker()
        connections = tracker

        let bootstrap = ServerBootstrap(group: elg)
            .serverChannelOption(.backlog, value: 128)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .detectingLostPeers()
            .childChannelInitializer { channel in
                tracker.add(channel)
                let wsUpgrader = Self.adminUpgrader(tracker: tracker) { transport in
                    await LocalAdminControlServer.runAdminSession(
                        transport: transport,
                        dispatcher: disp,
                        daemonIdentity: identity,
                        onOpenTunnelChannel: openHandler
                    )
                }

                let httpHandler = LANHTTPRequestHandler(
                    dispatcher: disp,
                    tlsSHA256Fingerprint: capturedSHA256,
                    adminAssetsDirectory: assetsDir,
                    connections: tracker
                )

                let upgradeConfig: NIOHTTPServerUpgradeConfiguration = (
                    upgraders: [wsUpgrader],
                    completionHandler: { ctx in
                        ctx.pipeline.removeHandler(httpHandler, promise: nil)
                    }
                )

                do {
                    if let sslContext {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: sslContext))
                    }
                    // SwiftNIO's own 400 would be a second response to a request that breaks off
                    // while `httpHandler` works on it.
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                        withServerUpgrade: upgradeConfig, withErrorHandling: false
                    )
                    try channel.pipeline.syncOperations.addHandler(httpHandler)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }

        let ch: any Channel
        do {
            ch = try await bootstrap.bind(host: config.bindHost, port: Int(config.port)).get()
        } catch {
            try? await elg.shutdownGracefully()
            throw error
        }

        let actualPort = UInt16(ch.localAddress?.port ?? Int(config.port))
        let info = serverInfo(port: actualPort, tlsEnabled: sslContext != nil, tlsSHA256: tlsSHA256, tlsShort: tlsShort)
        self.group = elg
        self.serverChannel = ch
        self.serverInfo = info
        return info
    }

    /// Lets a connection to `/ws` become a WebSocket (RFC 6455) and starts `runSession` on it.
    private static func adminUpgrader(
        tracker: AdminConnectionTracker,
        runSession: @escaping @Sendable (WebSocketAdminFrameTransport) async -> Void
    ) -> NIOWebSocketServerUpgrader {
        NIOWebSocketServerUpgrader(
            maxFrameSize: 16 * 1024 * 1024,
            automaticErrorHandling: true,
            shouldUpgrade: { ch, head in
                // Accept RFC 6455 upgrades on `/ws` (ignoring query string).
                let pathOnly = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri
                guard pathOnly == "/ws" else {
                    return ch.eventLoop.makeSucceededFuture(nil)
                }
                return ch.eventLoop.makeSucceededFuture(HTTPHeaders())
            },
            upgradePipelineHandler: { ch, _ in
                let (frameStream, frameCont) = AsyncStream.makeStream(of: Data.self)
                let budget = AdminInboundBudget { tracker.authenticated(ch) }
                let wsHandler = LANWebSocketInboundHandler(continuation: frameCont, budget: budget)
                return ch.pipeline.addHandlers([UnauthenticatedByteLimit(budget: budget)], position: .first).flatMap {
                    ch.pipeline.addHandler(wsHandler)
                }.map {
                    let transport = WebSocketAdminFrameTransport(
                        channel: ch,
                        incomingFrames: frameStream,
                        maskOutboundFrames: false,
                        budget: budget
                    )
                    tracker.run {
                        await runSession(transport)
                    }
                }
            }
        )
    }

    private func serverInfo(port: UInt16, tlsEnabled: Bool, tlsSHA256: String?, tlsShort: String?) -> LANFallbackServerInfo {
        let displayHost = (config.bindHost == "0.0.0.0" || config.bindHost == "::") ? "127.0.0.1"
            // An IPv6 address stands in brackets (RFC 3986 §3.2.2).
            : config.bindHost.contains(":") ? "[\(config.bindHost)]" : config.bindHost
        let httpScheme = tlsEnabled ? "https" : "http"
        let wsScheme = tlsEnabled ? "wss" : "ws"

        return LANFallbackServerInfo(
            bindHost: config.bindHost,
            port: port,
            tlsEnabled: tlsEnabled,
            tlsMode: config.tlsMode,
            tlsSHA256Fingerprint: tlsSHA256,
            tlsShortFingerprint: tlsShort,
            httpBaseURL: "\(httpScheme)://\(displayHost):\(port)",
            webSocketURL: "\(wsScheme)://\(displayHost):\(port)/ws"
        )
    }

    /// Stops the LAN HTTP/HTTPS + WS/WSS server cleanly.
    public func stop() async {
        serverInfo = nil
        if let ch = serverChannel {
            serverChannel = nil
            try? await ch.close().get()
        }
        if let elg = group {
            group = nil
            await connections.shutDown(elg)
            try? await elg.shutdownGracefully()
        }
    }

    private func buildServerSSLContext(hostName: String) throws -> (NIOSSLContext?, String?, String?) {
        switch config.tlsMode {
        case .behindReverseProxy:
            return (nil, nil, nil)

        case .autoSelfSigned:
            var sanIPs = ["127.0.0.1"]
            if config.bindHost != "0.0.0.0" && config.bindHost != "::" && config.bindHost != "127.0.0.1" {
                sanIPs.append(config.bindHost)
            }
            let identity: SelfSignedTLSIdentity
            if let dir = tlsDirectory {
                let certURL = dir.appendingPathComponent("lan-tls-cert.pem")
                let keyURL = dir.appendingPathComponent("lan-tls-key.pem")
                identity = try SelfSignedTLSIdentity.loadOrCreate(
                    certPath: certURL,
                    keyPath: keyURL,
                    commonName: hostName,
                    sanDNSNames: ["localhost", "aftertalk.local"],
                    sanIPv4Addresses: sanIPs
                )
            } else {
                identity = try SelfSignedTLSIdentity.generate(
                    commonName: hostName,
                    sanDNSNames: ["localhost", "aftertalk.local"],
                    sanIPv4Addresses: sanIPs
                )
            }
            let tlsCfg = try identity.makeServerTLSConfiguration()
            return (try NIOSSLContext(configuration: tlsCfg), identity.sha256Fingerprint, identity.shortFingerprint)

        case .customCertificate:
            guard let certPath = config.certificatePath, !certPath.isEmpty,
                  let keyPath = config.privateKeyPath, !keyPath.isEmpty else {
                throw DaemonError.invalidConfig("LAN fallback tls_mode 'custom_certificate' requires certificate_path and private_key_path.")
            }
            let certs = try NIOSSLCertificate.fromPEMFile(DaemonConfigStore.expandPath(certPath))
            guard let leaf = certs.first else {
                throw DaemonError.invalidConfig("No X.509 certificate found in '\(certPath)'.")
            }
            let key = try NIOSSLPrivateKey(file: DaemonConfigStore.expandPath(keyPath), format: .pem)
            var tlsCfg = TLSConfiguration.makeServerConfiguration(
                certificateChain: certs.map { .certificate($0) },
                privateKey: .privateKey(key)
            )
            tlsCfg.preferHybridKeyExchange()
            let fp = try SelfSignedTLSIdentity.sha256Fingerprint(of: leaf)
            let clean = SelfSignedTLSIdentity.normalizeFingerprint(fp)
            let short = "\(clean.prefix(4))-\(clean.dropFirst(4).prefix(4))"
            return (try NIOSSLContext(configuration: tlsCfg), fp, short)
        }
    }
}

// MARK: - Server HTTP Handler (`/healthz`, static `/admin/`)

/// Answers requests for the status and the management page, and hands over to WebSocket when a client asks.
///
/// `@unchecked`: SwiftNIO calls a handler only on its connection's event loop, which keeps its variables safe.
private final class LANHTTPRequestHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let dispatcher: RemoteAdminDispatcher
    private let tlsSHA256Fingerprint: String?
    private let adminAssetsDirectory: URL?

    /// Time a client may take between two parts of a request.
    private static let idleTimeout: TimeAmount = .seconds(30)
    private let connections: AdminConnectionTracker
    private var idleTimer: Scheduled<Void>?

    init(
        dispatcher: RemoteAdminDispatcher,
        tlsSHA256Fingerprint: String?,
        adminAssetsDirectory: URL?,
        connections: AdminConnectionTracker
    ) {
        self.connections = connections
        self.dispatcher = dispatcher
        self.tlsSHA256Fingerprint = tlsSHA256Fingerprint
        self.adminAssetsDirectory = adminAssetsDirectory
    }

    func handlerAdded(context: ChannelHandlerContext) {
        restartIdleTimer(context: context)
    }

    /// Also runs after a WebSocket upgrade, which removes this handler.
    func handlerRemoved(context: ChannelHandlerContext) {
        idleTimer?.cancel()
        idleTimer = nil
    }

    func channelInactive(context: ChannelHandlerContext) {
        idleTimer?.cancel()
        context.fireChannelInactive()
    }

    /// After a request that cannot be parsed, nothing on the connection can be trusted.
    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }

    /// Closes connections that send nothing, so they cannot use up the daemon's sockets.
    private func restartIdleTimer(context: ChannelHandlerContext) {
        idleTimer?.cancel()
        let channel = context.channel
        idleTimer = context.eventLoop.scheduleTask(in: Self.idleTimeout) {
            channel.close(promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        restartIdleTimer(context: context)
        switch unwrapInboundIn(data) {
        case .head(let head):
            let channel = context.channel
            let (disp, tlsFP, assetsDir) = (dispatcher, tlsSHA256Fingerprint, adminAssetsDirectory)
            connections.run {
                await Self.handleRequest(
                    head: head,
                    channel: channel,
                    dispatcher: disp,
                    tlsSHA256Fingerprint: tlsFP,
                    adminAssetsDirectory: assetsDir
                )
            }

        case .body:
            break // No request here has one.

        case .end:
            // The response, a large download for example, may take longer than the timeout.
            idleTimer?.cancel()
        }
    }

    private static func handleRequest(
        head: HTTPRequestHead,
        channel: any Channel,
        dispatcher: RemoteAdminDispatcher,
        tlsSHA256Fingerprint: String?,
        adminAssetsDirectory: URL?
    ) async {
        let pathOnly = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri

        // 1. Lightweight health check endpoint
        if head.method == .GET && pathOnly == "/healthz" {
            // Anyone on the network can ask, so this says nothing about the computer. The fingerprint is
            // that of the certificate the client was just shown.
            var payload: [String: Any] = ["ok": true]
            if let tlsSHA256Fingerprint {
                payload["tls_sha256_fingerprint"] = tlsSHA256Fingerprint
            }
            let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{\"ok\":true}".utf8)
            await writeSimpleResponse(channel: channel, status: .ok, contentType: "application/json", body: body)
            return
        }

        // 2. Optional static Browser Admin GUI assets (`GET /` or `GET /admin/...`)
        if head.method == .GET, let assetsDir = adminAssetsDirectory {
            let rel: String
            if pathOnly == "/" || pathOnly == "/admin" || pathOnly == "/admin/" {
                rel = "index.html"
            } else if pathOnly.hasPrefix("/admin/") {
                rel = String(pathOnly.dropFirst("/admin/".count))
            } else {
                rel = String(pathOnly.dropFirst(1))
            }
            if !rel.contains("..") {
                let candidate = assetsDir.appendingPathComponent(rel).standardizedFileURL
                let baseStd = assetsDir.standardizedFileURL.path
                let opened = try? await ChunkedFileTransfer.runFileIO {
                    guard candidate.path.hasPrefix(baseStd + "/") else { throw DaemonError.unauthorized(rel) }
                    return (try ChunkedFileTransfer.regularFileSize(at: candidate), try FileHandle(forReadingFrom: candidate))
                }
                if let (size, file) = opened {
                    defer { try? file.close() }
                    var headers = HTTPHeaders()
                    headers.add(name: "Content-Type", value: mimeType(for: candidate.pathExtension))
                    headers.add(name: "Content-Length", value: String(size))
                    headers.add(name: "Connection", value: "close")
                    // On failure the early close shows that the body is incomplete (RFC 9112 section 8).
                    try? await sendFile(
                        file, byteCount: size, head: HTTPResponseHead(version: .http1_1, status: .ok, headers: headers),
                        channel: channel
                    )
                    try? await channel.close().get()
                    return
                }
            }
        }

        await writeJSONError(channel: channel, status: .notFound, message: "Not found: \(pathOnly)")
    }

    /// Longest time a client may take to accept 64 KiB of a response.
    private static let writeTimeout: TimeAmount = .seconds(60)

    /// Sends `head` and `byteCount` bytes of `file`, never more than one piece ahead of the client.
    /// Closes the connection of a client that stops reading, which would hold the file open for good.
    private static func sendFile(
        _ file: FileHandle, byteCount: UInt64, head: HTTPResponseHead, channel: any Channel
    ) async throws {
        func send(_ part: HTTPServerResponsePart) async throws {
            let timer = channel.eventLoop.scheduleTask(in: writeTimeout) { channel.close(promise: nil) }
            defer { timer.cancel() }
            try await channel.writeAndFlush(part).get()
        }
        try await send(.head(head))
        // Never more than Content-Length, even when the file grows meanwhile.
        var remaining = byteCount
        while remaining > 0 {
            let count = Int(min(remaining, 65_536))
            let chunk = try await ChunkedFileTransfer.runFileIO { try file.read(upToCount: count) ?? Data() }
            guard !chunk.isEmpty else {
                throw DaemonError.operationFailed("The file became shorter during the download.")
            }
            remaining -= UInt64(chunk.count)
            var buffer = channel.allocator.buffer(capacity: chunk.count)
            buffer.writeBytes(chunk)
            try await send(.body(.byteBuffer(buffer)))
        }
        try await send(.end(nil))
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "wasm": return "application/wasm"
        case "png": return "image/png"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }

    private static func writeJSONError(
        channel: any Channel,
        status: HTTPResponseStatus,
        message: String
    ) async {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data("{\"error\":\"error\"}".utf8)
        await writeSimpleResponse(
            channel: channel, status: status, contentType: "application/json", body: body
        )
    }

    private static func writeSimpleResponse(
        channel: any Channel,
        status: HTTPResponseStatus,
        contentType: String,
        body: Data
    ) async {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: contentType)
        headers.add(name: "Content-Length", value: String(body.count))
        headers.add(name: "Connection", value: "close")
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        var buf = channel.allocator.buffer(capacity: body.count)
        buf.writeBytes(body)
        channel.write(HTTPServerResponsePart.head(head), promise: nil)
        channel.write(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
        _ = try? await channel.writeAndFlush(HTTPServerResponsePart.end(nil)).get()
        try? await channel.close().get()
    }
}

// MARK: - RFC 6455 Binary WebSocket Frame Transport

/// Adapts an upgraded RFC 6455 `NIOWebSocket` channel into ``AdminFrameTransport``
/// so Plane 1 CBOR (`0x01`) and Plane 2 Binary Tunnel (`0x02`) run unchanged over
/// LAN `ws://` / `wss://`.
final class WebSocketAdminFrameTransport: AdminFrameTransport, Sendable {
    var remoteAddress: String? { channel.remoteAddress?.adminClientAddress }
    private let channel: any Channel
    let incomingFrames: AsyncStream<Data>
    private let maskOutboundFrames: Bool
    private let budget: AdminInboundBudget?
    private let ownedGroup: MultiThreadedEventLoopGroup?
    private let closing = OneTimeTask()

    init(
        channel: any Channel,
        incomingFrames: AsyncStream<Data>,
        maskOutboundFrames: Bool,
        budget: AdminInboundBudget? = nil,
        ownedGroup: MultiThreadedEventLoopGroup? = nil
    ) {
        self.budget = budget
        self.channel = channel
        self.incomingFrames = incomingFrames
        self.maskOutboundFrames = maskOutboundFrames
        self.ownedGroup = ownedGroup
    }

    func sendFrame(_ data: Data) async throws {
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        let maskKey: WebSocketMaskingKey? = maskOutboundFrames
            ? WebSocketMaskingKey([
                UInt8.random(in: 0...255),
                UInt8.random(in: 0...255),
                UInt8.random(in: 0...255),
                UInt8.random(in: 0...255),
            ])
            : nil
        let frame = WebSocketFrame(fin: true, opcode: .binary, maskKey: maskKey, data: buf)
        try await channel.writeAndFlush(frame).get()
    }

    func frameConsumed(byteCount: Int) { budget?.release(byteCount) }
    func sessionAuthenticated() { budget?.sessionAuthenticated() }

    func close() async {
        await closing.run { [channel, ownedGroup] in
            try? await channel.close().get()
            if let ownedGroup {
                try? await ownedGroup.shutdownGracefully()
            }
        }
    }
}

/// Closes a connection that sends too much before it has authenticated. It stands before the
/// WebSocket decoder, which collects a whole frame of up to 16 MiB before it passes it on.
private final class UnauthenticatedByteLimit: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    private let budget: AdminInboundBudget

    init(budget: AdminInboundBudget) {
        self.budget = budget
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard budget.admitUnframed(unwrapInboundIn(data).readableBytes) else {
            context.close(promise: nil)
            return
        }
        context.fireChannelRead(data)
    }
}

/// Puts the messages of a WebSocket together from its frames and passes them on.
///
/// `@unchecked`: SwiftNIO calls a handler only on its connection's event loop, which keeps its variables safe.
private final class LANWebSocketInboundHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let continuation: AsyncStream<Data>.Continuation
    /// Set on the daemon side only: limits what an accepted connection can make it hold.
    private let budget: AdminInboundBudget?
    /// Largest message after reassembly, the same as the largest single frame.
    private static let maximumMessageSize = 16 * 1024 * 1024
    private var fragmentedBuffer = Data()
    private var inFragment = false

    init(continuation: AsyncStream<Data>.Continuation, budget: AdminInboundBudget? = nil) {
        self.continuation = continuation
        self.budget = budget
    }

    /// Passes on a complete message, or closes a connection that has too much waiting.
    private func deliver(_ message: Data, context: ChannelHandlerContext) {
        guard budget?.admit(message.count) ?? true else {
            closeOversized(context: context)
            return
        }
        continuation.yield(message)
    }

    /// Closes with status 1009, "message too big" (RFC 6455 section 7.4.1).
    private func closeOversized(context: ChannelHandlerContext) {
        fragmentedBuffer = Data()
        inFragment = false
        continuation.finish()
        var reason = context.channel.allocator.buffer(capacity: 2)
        reason.write(webSocketErrorCode: .messageTooLarge)
        let close = WebSocketFrame(fin: true, opcode: .connectionClose, data: reason)
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(close)).whenComplete { _ in
            channel.close(promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        var unmasked = frame.unmaskedData
        let bytes = unmasked.readBytes(length: unmasked.readableBytes) ?? []

        switch frame.opcode {
        case .binary:
            if frame.fin {
                deliver(Data(bytes), context: context)
            } else {
                fragmentedBuffer = Data(bytes)
                inFragment = true
            }
        case .continuation:
            if inFragment {
                // RFC 6455 section 5.4 sets no limit on the number of fragments, so the total
                // needs its own limit.
                let limit = min(Self.maximumMessageSize, budget?.currentLimit ?? .max)
                guard fragmentedBuffer.count + bytes.count <= limit else {
                    closeOversized(context: context)
                    return
                }
                fragmentedBuffer.append(contentsOf: bytes)
                if frame.fin {
                    let full = fragmentedBuffer
                    fragmentedBuffer.removeAll(keepingCapacity: false)
                    inFragment = false
                    deliver(full, context: context)
                }
            }
        case .ping:
            // A peer that reads nothing gets no more pongs, which would pile up here. A later pong also
            // answers the pings before it (RFC 6455 section 5.5.3).
            guard context.channel.isWritable else { break }
            var pongBuf = context.channel.allocator.buffer(capacity: bytes.count)
            pongBuf.writeBytes(bytes)
            let pong = WebSocketFrame(fin: true, opcode: .pong, data: pongBuf)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        case .connectionClose:
            continuation.finish()
            context.close(promise: nil)
        default:
            break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        continuation.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        continuation.finish()
        context.close(promise: nil)
    }
}

// MARK: - Fingerprint-Pinned Client Connectors (`ws://`, `wss://`, `http://`, `https://`)

/// Client connector speaking the exact same CBOR + Binary Tunnel admin protocol
/// over a LAN `ws://` or fingerprint-pinned `wss://` endpoint.
public enum LANWebSocketClientConnector {
    /// Performs a lightweight, non-blocking TLS handshake probe against a `wss://`
    /// endpoint to retrieve the server's leaf X.509 certificate SHA-256 fingerprint
    /// for Trust-On-First-Use (TOFU) verification before transmitting any credentials.
    public static func probeServerCertificateFingerprint(
        webSocketURL: String,
        timeoutSeconds: Int64 = 6
    ) async throws -> String {
        try await probeServerCertificateInfo(
            webSocketURL: webSocketURL,
            timeoutSeconds: timeoutSeconds
        ).sha256Fingerprint
    }

    /// Performs a lightweight, non-blocking TLS handshake probe against a `wss://`
    /// endpoint to retrieve the server's leaf X.509 certificate metadata and SHA-256
    /// fingerprint for Trust-On-First-Use (TOFU) verification before transmitting any credentials.
    public static func probeServerCertificateInfo(
        webSocketURL: String,
        timeoutSeconds: Int64 = 6
    ) async throws -> TLSCertificateSummary {
        guard let url = URL(string: webSocketURL),
              url.scheme?.lowercased() == "wss",
              let host = url.host, !host.isEmpty else {
            throw DaemonError.invalidArgument("Expected a wss:// URL to inspect TLS certificate.")
        }
        let port = url.port ?? 443
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        var tlsCfg = TLSConfiguration.makeHybridClientConfiguration()
        tlsCfg.certificateVerification = .noHostnameVerification
        let sslContext = try NIOSSLContext(configuration: tlsCfg)
        let sniHost = isIPLiteral(host) ? nil : host
        let summaryPromise = group.next().makePromise(of: TLSCertificateSummary.self)

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(timeoutSeconds))
            .channelInitializer { channel in
                do {
                    let handler = try NIOSSLClientHandler(
                        context: sslContext,
                        serverHostname: sniHost,
                        customVerificationCallback: { certs, verifyPromise in
                            if let leaf = certs.first,
                               let summary = try? SelfSignedTLSIdentity.summarizeCertificate(leaf) {
                                summaryPromise.succeed(summary)
                            } else {
                                summaryPromise.fail(DaemonError.operationFailed("Server did not present a readable TLS certificate."))
                            }
                            // Terminate probe immediately after reading the leaf certificate;
                            // no HTTP/WebSocket or admin credentials are ever sent during probe.
                            verifyPromise.succeed(.failed)
                        }
                    )
                    try channel.pipeline.syncOperations.addHandler(handler)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    summaryPromise.fail(error)
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }

        let channel: any Channel
        do {
            channel = try await bootstrap.connect(host: host, port: port).get()
        } catch {
            // A refused TCP connection never installs the close handler below.
            summaryPromise.fail(error)
            try? await group.shutdownGracefully()
            throw error
        }

        let timer = channel.eventLoop.scheduleTask(in: .seconds(timeoutSeconds)) {
            summaryPromise.fail(DaemonError.operationFailed("Timed out waiting for TLS certificate from \(host):\(port)."))
            channel.close(promise: nil)
        }
        channel.closeFuture.whenComplete { _ in
            timer.cancel()
            summaryPromise.fail(DaemonError.operationFailed("Connection closed before TLS certificate was received."))
        }

        do {
            let summary = try await summaryPromise.futureResult.get()
            timer.cancel()
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            return summary
        } catch {
            timer.cancel()
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }

    /// Connects to `ws://host:port/ws` or `wss://host:port/ws`, verifies optional
    /// SHA-256 TLS certificate pinning, and performs single-use `aftadmin1...` pairing.
    public static func connectAndPair(
        webSocketURL: String,
        clientIdentity: NodeIdentity,
        clientLabel: String,
        pairingKey: AdminPairingKey,
        expectedTLSFingerprint: String? = nil
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        try await connect(
            webSocketURL: webSocketURL,
            clientIdentity: clientIdentity,
            daemonID: pairingKey.daemonID,
            credential: .pairingKey(pairingKey, clientLabel: clientLabel),
            expectedTLSFingerprint: expectedTLSFingerprint
        )
    }

    /// Connects to `ws://host:port/ws` or `wss://host:port/ws` with an already-paired
    /// client identity and optional SHA-256 TLS fingerprint pinning.
    public static func connectAuthenticated(
        webSocketURL: String,
        clientIdentity: NodeIdentity,
        daemonPeerID: String,
        expectedTLSFingerprint: String? = nil
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        let daemonID = try LocalAdminControlClientConnector.resolveDaemonID(daemonPeerID)
        return try await connect(
            webSocketURL: webSocketURL,
            clientIdentity: clientIdentity,
            daemonID: daemonID,
            credential: .pairedIdentity,
            expectedTLSFingerprint: expectedTLSFingerprint
        )
    }

    private static func connect(
        webSocketURL: String,
        clientIdentity: NodeIdentity,
        daemonID: Data,
        credential: AdminClientHandshake.Credential,
        expectedTLSFingerprint: String?
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        guard let url = URL(string: webSocketURL),
              let scheme = url.scheme?.lowercased(),
              (scheme == "ws" || scheme == "wss"),
              let host = url.host else {
            throw DaemonError.invalidArgument("Invalid WebSocket URL '\(webSocketURL)' (expected ws:// or wss://).")
        }
        let useTLS = (scheme == "wss")
        let port = url.port ?? (useTLS ? 443 : 80)
        let path = url.path.isEmpty ? "/ws" : url.path

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let sslContext = try makePinnedClientSSLContext(useTLS: useTLS, expectedFingerprint: expectedTLSFingerprint)
        let expectedNorm = expectedTLSFingerprint.map(SelfSignedTLSIdentity.normalizeFingerprint)

        let (rawStream, rawCont) = AsyncStream.makeStream(of: Data.self)
        let upgradePromise = group.next().makePromise(of: (any Channel).self)
        let sniHost = isIPLiteral(host) ? nil : host

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(8))
            .detectingLostPeers()
            .channelInitializer { channel in
                let httpHandler = LANWSClientUpgradeRequestHandler(host: (host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host) + ":\(port)", path: path)
                let wsUpgrader = NIOWebSocketClientUpgrader(
                    requestKey: Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(),
                    maxFrameSize: 16 * 1024 * 1024,
                    automaticErrorHandling: true
                ) { ch, _ in
                    let wsHandler = LANWebSocketInboundHandler(continuation: rawCont)
                    return ch.pipeline.addHandler(wsHandler).map {
                        upgradePromise.succeed(ch)
                    }
                }
                let upgradeCfg: NIOHTTPClientUpgradeConfiguration = (
                    upgraders: [wsUpgrader],
                    completionHandler: { ctx in
                        ctx.pipeline.removeHandler(httpHandler, promise: nil)
                    }
                )
                do {
                    if let sslContext {
                        let sslHandler = try makeClientSSLHandler(
                            context: sslContext,
                            sniHost: sniHost,
                            expectedNormalizedFingerprint: expectedNorm
                        )
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    try channel.pipeline.syncOperations.addHTTPClientHandlers(withClientUpgrade: upgradeCfg)
                    try channel.pipeline.syncOperations.addHandler(httpHandler)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }

        let rawChannel: any Channel
        do {
            rawChannel = try await bootstrap.connect(host: host, port: port).get()
        } catch {
            upgradePromise.fail(error)
            try? await group.shutdownGracefully()
            throw error
        }

        let upgraded: any Channel
        do {
            upgraded = try await waitForUpgrade(
                of: rawChannel, promise: upgradePromise, useTLS: useTLS, hasFingerprint: expectedNorm != nil
            )
        } catch {
            try? await rawChannel.close().get()
            try? await group.shutdownGracefully()
            throw error
        }

        let transport = WebSocketAdminFrameTransport(
            channel: upgraded,
            incomingFrames: rawStream,
            maskOutboundFrames: true,
            ownedGroup: group
        )
        return try await AdminClientHandshake.establish(
            over: transport,
            clientIdentity: clientIdentity,
            daemonID: daemonID,
            credential: credential
        )
    }

    /// Waits until the host has made the connection a WebSocket.
    ///
    /// - Parameter hasFingerprint: Whether the user gave the fingerprint of the host's certificate,
    ///   which decides what the error says.
    private static func waitForUpgrade(
        of rawChannel: any Channel,
        promise upgradePromise: EventLoopPromise<any Channel>,
        useTLS: Bool,
        hasFingerprint: Bool
    ) async throws -> any Channel {
        let timeoutTask = rawChannel.eventLoop.scheduleTask(in: .seconds(8)) {
            upgradePromise.fail(DaemonError.operationFailed("WebSocket upgrade timed out."))
            rawChannel.close(promise: nil)
        }
        rawChannel.closeFuture.whenComplete { _ in
            timeoutTask.cancel()
            let reason = if !useTLS {
                "The host did not accept the WebSocket connection."
            } else if hasFingerprint {
                "The host did not accept the connection, or its TLS certificate has another fingerprint."
            } else {
                "The host did not accept the connection, or its TLS certificate is not from a known authority. "
                    + "A daemon that made its own certificate prints the SHA-256 fingerprint when it starts: give that as the TLS fingerprint."
            }
            upgradePromise.fail(DaemonError.operationFailed(reason))
        }

        defer { timeoutTask.cancel() }
        let upgraded = try await upgradePromise.futureResult.get()
        // The user may have dismissed the dialog during the TLS upgrade.
        // Stop before beginning the single-use invite handshake.
        try Task.checkCancellation()
        return upgraded
    }
}

// MARK: - Client TLS Helpers

func makePinnedClientSSLContext(useTLS: Bool, expectedFingerprint: String?) throws -> NIOSSLContext? {
    guard useTLS else { return nil }
    var tlsCfg = TLSConfiguration.makeHybridClientConfiguration()
    tlsCfg.applicationProtocols = ["http/1.1"]
    // Keep certificateVerification enabled (never `.none`!) so BoringSSL actually
    // invokes `customVerificationCallback` for strict SHA-256 certificate pinning.
    if expectedFingerprint != nil {
        tlsCfg.certificateVerification = .noHostnameVerification
    }
    return try NIOSSLContext(configuration: tlsCfg)
}

func makeClientSSLHandler(
    context: NIOSSLContext,
    sniHost: String?,
    expectedNormalizedFingerprint: String?
) throws -> NIOSSLClientHandler {
    if let expected = expectedNormalizedFingerprint {
        return try NIOSSLClientHandler(
            context: context,
            serverHostname: sniHost,
            customVerificationCallback: { certs, promise in
                guard let leaf = certs.first,
                      let actualFP = try? SelfSignedTLSIdentity.sha256Fingerprint(of: leaf) else {
                    promise.succeed(.failed)
                    return
                }
                let actualNorm = SelfSignedTLSIdentity.normalizeFingerprint(actualFP)
                promise.succeed(actualNorm == expected ? .certificateVerified : .failed)
            }
        )
    }
    return try NIOSSLClientHandler(context: context, serverHostname: sniHost)
}

func isIPLiteral(_ host: String) -> Bool {
    var addr4 = in_addr()
    if host.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 { return true }
    var addr6 = in6_addr()
    if host.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 { return true }
    return false
}

/// Sends the request that turns a client's HTTP connection into a WebSocket.
private final class LANWSClientUpgradeRequestHandler: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let host: String
    private let path: String

    init(host: String, path: String) {
        self.host = host
        self.path = path
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: host)
        headers.add(name: "Content-Length", value: "0")
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Non-upgrade HTTP error response -> close channel so upgrade promise fails cleanly.
        if case .end = unwrapInboundIn(data) {
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        // Close immediately on TLS handshake / certificate-pinning rejection so upgrade fails cleanly.
        context.close(promise: nil)
    }
}

#endif
