// RetroHTTPProxyServer.swift
// RetroProxy
//
// HTTP/1.0-1.1 proxy server for Classic Mac browsers (Netscape, IE, MacWeb,
// Classilla, iCab). Terminates modern TLS 1.2/1.3 upstream via SwiftNIO + NIOSSL,
// de-chunks & decompresses gzip/deflate bodies, applies TLS downgrade / Retro /
// Wayback transformations, and serves clean plaintext HTTP/1.0-1.1 responses.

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

private let httpProxyLogger = Logger(label: "com.codebutler.aftertalk.retroproxy.http")

public enum RetroProxyServerError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedPlatform
    case alreadyRunning
    case invalidBindAddress(String)
    case upstreamConnectionFailed(String)
    case upstreamTimeout
    case invalidWaybackDate(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "RetroProxy server networking is not supported on this platform."
        case .alreadyRunning:
            return "Server is already running."
        case .invalidBindAddress(let addr):
            return "Could not bind to address \(addr)."
        case .upstreamConnectionFailed(let detail):
            return "Upstream connection failed: \(detail)"
        case .upstreamTimeout:
            return "Upstream server timed out."
        case .invalidWaybackDate(let date):
            return "Invalid Wayback Machine date '\(date)'. Expected YYYYMMDD (e.g. 19991231)."
        }
    }
}

#if !os(WASI)

public actor RetroHTTPProxyServer {
    public private(set) var configuration: RetroHTTPProxyConfiguration
    public nonisolated let logBuffer: RetroProxyLogBuffer

    private var group: MultiThreadedEventLoopGroup?
    private var serverChannel: Channel?
    private var boundPort: UInt16 = 0
    private var activeConnections: Int = 0
    private var totalRequests: UInt64 = 0
    private var totalBytesTransferred: UInt64 = 0
    private var httpsHosts: Set<String> = []

    public init(
        configuration: RetroHTTPProxyConfiguration = RetroHTTPProxyConfiguration(),
        logBuffer: RetroProxyLogBuffer = RetroProxyLogBuffer()
    ) {
        self.configuration = configuration
        self.logBuffer = logBuffer
    }

    public var isRunning: Bool {
        serverChannel != nil
    }

    public func updateConfiguration(_ newConfig: RetroHTTPProxyConfiguration) {
        self.configuration = newConfig
    }

    public func stats() -> RetroHTTPProxyStats {
        RetroHTTPProxyStats(
            activeConnections: activeConnections,
            totalRequests: totalRequests,
            totalBytesTransferred: totalBytesTransferred,
            boundPort: boundPort
        )
    }

    /// Starts listening for Classic Mac HTTP proxy requests and returns the actual bound port.
    @discardableResult
    public func start() async throws -> UInt16 {
        guard serverChannel == nil else {
            throw RetroProxyServerError.alreadyRunning
        }

        if configuration.transformMode == .wayback &&
            !WaybackURLRewriter.isValidDatePin(configuration.waybackDate) {
            throw RetroProxyServerError.invalidWaybackDate(configuration.waybackDate)
        }

        let elg = MultiThreadedEventLoopGroup(numberOfThreads: max(2, min(4, System.coreCount)))
        self.group = elg

        let serverRef = self
        let bootstrap = ServerBootstrap(group: elg)
            .serverChannelOption(ChannelOptions.backlog, value: 128)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(
                    HTTPProxyClientHandler(server: serverRef, eventLoopGroup: elg)
                )
            }

        do {
            let channel = try await bootstrap.bind(
                host: configuration.bindHost,
                port: Int(configuration.port)
            ).get()
            self.serverChannel = channel
            let actualPort = UInt16(channel.localAddress?.port ?? Int(configuration.port))
            self.boundPort = actualPort
            httpProxyLogger.info("Retro HTTP Proxy listening on \(configuration.bindHost):\(actualPort) [mode=\(configuration.transformMode.rawValue)]")
            return actualPort
        } catch {
            try? await elg.shutdownGracefully()
            self.group = nil
            throw error
        }
    }

    public func stop() async {
        if let ch = serverChannel {
            serverChannel = nil
            try? await ch.close().get()
        }
        if let elg = group {
            group = nil
            try? await elg.shutdownGracefully()
        }
        boundPort = 0
        activeConnections = 0
    }

    // MARK: - Connection Accounting & Host Cache

    fileprivate func incrementActiveConnections() {
        activeConnections += 1
    }

    fileprivate func decrementActiveConnections() {
        activeConnections = max(0, activeConnections - 1)
    }

    fileprivate func recordRequest(bytes: UInt64) {
        totalRequests &+= 1
        totalBytesTransferred &+= bytes
    }

    fileprivate func rememberHTTPSHost(_ host: String) {
        httpsHosts.insert(host.lowercased())
    }

    fileprivate func hostPrefersHTTPS(_ host: String) -> Bool {
        httpsHosts.contains(host.lowercased())
    }

    // MARK: - Core Proxy Pipeline

    fileprivate func processRequest(
        _ request: HTTPRequest,
        clientAddress: String,
        eventLoopGroup: EventLoopGroup
    ) async -> HTTPResponse {
        let cfg = self.configuration

        let originalEndpoint: HTTPTargetEndpoint
        do {
            originalEndpoint = try request.resolvedEndpoint()
        } catch {
            let resp = HTTPResponse.plainError(
                statusCode: 400,
                title: "Bad Request",
                message: "Could not determine target URL: \(error.localizedDescription)",
                clientHTTPVersion: request.version
            )
            logBuffer.append(
                kind: .httpProxy,
                clientAddress: clientAddress,
                summary: "\(request.method) \(request.target)",
                status: "400 Bad Request",
                bytesTransferred: UInt64(resp.body.count),
                isError: true
            )
            recordRequest(bytes: UInt64(resp.body.count))
            return resp
        }

        // Determine initial upstream endpoint based on mode
        let initialEndpoint: HTTPTargetEndpoint
        var allowPlainHTTPFallback = false

        if cfg.transformMode == .wayback,
           let archiveEP = WaybackURLRewriter.archiveEndpoint(
               for: originalEndpoint,
               datePin: cfg.waybackDate,
               waybackBaseURL: cfg.waybackBaseURL
           ) {
            initialEndpoint = archiveEP
        } else if originalEndpoint.scheme == "http" &&
                  originalEndpoint.port == 80 &&
                  (cfg.upgradeHTTPToHTTPS || hostPrefersHTTPS(originalEndpoint.host)) {
            initialEndpoint = originalEndpoint.withScheme("https")
            allowPlainHTTPFallback = true
        } else {
            initialEndpoint = originalEndpoint
        }

        do {
            var currentEndpoint = initialEndpoint
            var upstreamResponse: HTTPResponse
            do {
                upstreamResponse = try await Self.fetchUpstream(
                    request: request,
                    endpoint: currentEndpoint,
                    allowInsecureTLS: cfg.allowInsecureUpstreamTLS,
                    timeoutSeconds: cfg.connectTimeoutSeconds,
                    maxBodyBytes: cfg.maxBodyBytes,
                    eventLoopGroup: eventLoopGroup
                )
            } catch {
                if allowPlainHTTPFallback {
                    currentEndpoint = originalEndpoint
                    upstreamResponse = try await Self.fetchUpstream(
                        request: request,
                        endpoint: currentEndpoint,
                        allowInsecureTLS: cfg.allowInsecureUpstreamTLS,
                        timeoutSeconds: cfg.connectTimeoutSeconds,
                        maxBodyBytes: cfg.maxBodyBytes,
                        eventLoopGroup: eventLoopGroup
                    )
                } else {
                    throw error
                }
            }

            // Transparently follow same-URL HTTP->HTTPS upgrade redirects (and Wayback
            // archive redirects) so vintage browsers never enter an infinite redirect loop.
            let canFollow = (request.method == "GET" || request.method == "HEAD")
            var hops = 0
            while canFollow && hops < 4 &&
                  [301, 302, 303, 307, 308].contains(upstreamResponse.statusCode),
                  let rawLocation = upstreamResponse.headerValue(named: "Location"),
                  let resolvedRedirect = Self.resolveRedirectLocation(rawLocation, relativeTo: currentEndpoint) {
                let isSameHostHTTPSUpgrade =
                    currentEndpoint.scheme == "http" &&
                    resolvedRedirect.scheme == "https" &&
                    resolvedRedirect.host.lowercased() == currentEndpoint.host.lowercased() &&
                    resolvedRedirect.pathAndQuery == currentEndpoint.pathAndQuery

                let isWaybackRedirect =
                    cfg.transformMode == .wayback &&
                    resolvedRedirect.host.lowercased() == currentEndpoint.host.lowercased() &&
                    resolvedRedirect.pathAndQuery.hasPrefix("/web/")

                if isSameHostHTTPSUpgrade || isWaybackRedirect {
                    if isSameHostHTTPSUpgrade {
                        rememberHTTPSHost(resolvedRedirect.host)
                    }
                    currentEndpoint = resolvedRedirect
                    upstreamResponse = try await Self.fetchUpstream(
                        request: request,
                        endpoint: currentEndpoint,
                        allowInsecureTLS: cfg.allowInsecureUpstreamTLS,
                        timeoutSeconds: cfg.connectTimeoutSeconds,
                        maxBodyBytes: cfg.maxBodyBytes,
                        eventLoopGroup: eventLoopGroup
                    )
                    hops += 1
                } else {
                    if resolvedRedirect.scheme == "https" {
                        rememberHTTPSHost(resolvedRedirect.host)
                    }
                    break
                }
            }

            let transformed = Self.transformResponse(
                upstreamResponse,
                originalEndpoint: originalEndpoint,
                clientHTTPVersion: request.version,
                isHeadRequest: request.method == "HEAD",
                configuration: cfg
            )

            let byteCount = UInt64(transformed.body.count)
            recordRequest(bytes: byteCount)
            logBuffer.append(
                kind: .httpProxy,
                clientAddress: clientAddress,
                summary: "\(request.method) \(originalEndpoint.absoluteURLString)",
                status: "\(transformed.statusCode) \(transformed.reasonPhrase)",
                bytesTransferred: byteCount,
                isError: transformed.statusCode >= 500
            )
            return transformed
        } catch {
            let statusCode = (error as? RetroProxyServerError) == .upstreamTimeout ? 504 : 502
            let title = statusCode == 504 ? "Gateway Timeout" : "Bad Gateway"
            let errResp = HTTPResponse.plainError(
                statusCode: statusCode,
                title: title,
                message: "Could not fetch \(originalEndpoint.absoluteURLString): \(error.localizedDescription)",
                clientHTTPVersion: request.version
            )
            recordRequest(bytes: UInt64(errResp.body.count))
            logBuffer.append(
                kind: .httpProxy,
                clientAddress: clientAddress,
                summary: "\(request.method) \(originalEndpoint.absoluteURLString)",
                status: "\(statusCode) \(title)",
                bytesTransferred: UInt64(errResp.body.count),
                isError: true
            )
            return errResp
        }
    }

    // MARK: - Response Transformation

    public static func transformResponse(
        _ upstream: HTTPResponse,
        originalEndpoint: HTTPTargetEndpoint,
        clientHTTPVersion: String,
        isHeadRequest: Bool,
        configuration: RetroHTTPProxyConfiguration
    ) -> HTTPResponse {
        var response = upstream
        response.version = clientHTTPVersion

        // 1. Decompress gzip / deflate bodies so vintage browsers receive plaintext
        if !isHeadRequest, let encoding = response.headerValue(named: "Content-Encoding"), !response.body.isEmpty {
            if let decompressed = try? HTTPDecompressor.decompress(
                response.body,
                contentEncoding: encoding,
                maxOutputBytes: max(configuration.maxBodyBytes * 2, HTTPDecompressor.defaultMaxOutputBytes)
            ) {
                response.body = decompressed
                response.removeHeader("Content-Encoding")
            }
        }

        // 2. Rewrite Location & Set-Cookie headers
        response.headers = HTMLRewriter.rewriteResponseHeaders(
            response.headers,
            mode: configuration.transformMode
        )

        // 3. Transform body based on Content-Type and mode
        if !isHeadRequest, !response.body.isEmpty,
           let contentType = response.headerValue(named: "Content-Type") {
            let mediaType = contentType
                .split(separator: ";", maxSplits: 1)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""

            if mediaType == "text/html" || mediaType == "application/xhtml+xml" {
                let decoded = decodeHTMLString(response.body)
                let rewritten: String
                switch configuration.transformMode {
                case .passthrough:
                    rewritten = HTMLRewriter.rewriteHTMLForTLSDowngrade(decoded, unwrapWayback: false)
                case .wayback:
                    rewritten = HTMLRewriter.rewriteHTMLForTLSDowngrade(decoded, unwrapWayback: true)
                case .retro:
                    rewritten = HTMLRewriter.simplifyHTMLForRetroBrowser(
                        decoded,
                        pageURL: originalEndpoint.absoluteURLString
                    )
                    response.setHeader("Content-Type", value: "text/html; charset=iso-8859-1")
                }
                response.body = Data(rewritten.utf8)
            } else if mediaType == "text/css" {
                let decoded = decodeHTMLString(response.body)
                let rewritten = HTMLRewriter.rewriteCSSForTLSDowngrade(
                    decoded,
                    unwrapWayback: configuration.transformMode == .wayback
                )
                response.body = Data(rewritten.utf8)
            } else if configuration.transformMode == .retro &&
                      configuration.transcodeModernImages &&
                      RetroImageTranscoder.shouldTranscode(contentType: contentType) {
                let transcoded = RetroImageTranscoder.transcodeIfNeeded(
                    data: response.body,
                    contentType: contentType,
                    maxWidth: configuration.maxImageWidth
                )
                if transcoded.wasTranscoded {
                    response.body = transcoded.data
                    response.setHeader("Content-Type", value: transcoded.contentType)
                }
            }
        }

        return response
    }

    private static func decodeHTMLString(_ data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return latin1
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func resolveRedirectLocation(
        _ location: String,
        relativeTo base: HTTPTargetEndpoint
    ) -> HTTPTargetEndpoint? {
        let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let abs = HTTPTargetEndpoint.parse(absoluteURL: trimmed) {
            return abs
        }
        if trimmed.hasPrefix("//") {
            return HTTPTargetEndpoint.parse(absoluteURL: "\(base.scheme):\(trimmed)")
        }
        if trimmed.hasPrefix("/") {
            return HTTPTargetEndpoint(scheme: base.scheme, host: base.host, port: base.port, pathAndQuery: trimmed)
        }
        return HTTPTargetEndpoint(scheme: base.scheme, host: base.host, port: base.port, pathAndQuery: "/\(trimmed)")
    }

    // MARK: - Upstream SwiftNIO + NIOSSL HTTP/HTTPS Fetcher

    private static func fetchUpstream(
        request: HTTPRequest,
        endpoint: HTTPTargetEndpoint,
        allowInsecureTLS: Bool,
        timeoutSeconds: Int,
        maxBodyBytes: Int,
        eventLoopGroup: EventLoopGroup
    ) async throws -> HTTPResponse {
        let isHTTPS = (endpoint.scheme == "https")
        let sslContext: NIOSSLContext?
        if isHTTPS {
            var tlsConfig = TLSConfiguration.makeClientConfiguration()
            if allowInsecureTLS {
                tlsConfig.certificateVerification = .none
            }
            sslContext = try NIOSSLContext(configuration: tlsConfig)
        } else {
            sslContext = nil
        }

        let responsePromise = eventLoopGroup.next().makePromise(of: HTTPResponse.self)
        let requestBytes = request.serializeUpstreamRequest(endpoint: endpoint)
        let isHead = (request.method.uppercased() == "HEAD")
        let sniHost = RetroTLSBridgeServer.sniHostname(for: endpoint.host)

        let bootstrap = ClientBootstrap(group: eventLoopGroup)
            .connectTimeout(.seconds(Int64(max(1, timeoutSeconds))))
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let sslContext {
                        let sslHandler = try NIOSSLClientHandler(
                            context: sslContext,
                            serverHostname: sniHost
                        )
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    try channel.pipeline.syncOperations.addHandler(
                        UpstreamHTTPResponseHandler(
                            requestBytes: requestBytes,
                            isHeadRequest: isHead,
                            maxBodyBytes: maxBodyBytes,
                            promise: responsePromise
                        )
                    )
                }
            }

        let channel: Channel
        do {
            channel = try await bootstrap.connect(host: endpoint.host, port: Int(endpoint.port)).get()
        } catch {
            responsePromise.fail(error)
            throw RetroProxyServerError.upstreamConnectionFailed("\(endpoint.host):\(endpoint.port) — \(error.localizedDescription)")
        }

        // Schedule read timeout
        let timeoutTask = channel.eventLoop.scheduleTask(in: .seconds(Int64(max(5, timeoutSeconds * 2)))) {
            responsePromise.fail(RetroProxyServerError.upstreamTimeout)
            channel.close(promise: nil)
        }

        defer {
            timeoutTask.cancel()
            channel.close(promise: nil)
        }

        return try await responsePromise.futureResult.get()
    }
}

// MARK: - Client Connection Channel Handler

private final class HTTPProxyClientHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let server: RetroHTTPProxyServer
    private let eventLoopGroup: EventLoopGroup
    private var buffer = Data()
    private var handlingRequest = false
    private var countedActive = false
    private var clientAddressString = "unknown"

    init(server: RetroHTTPProxyServer, eventLoopGroup: EventLoopGroup) {
        self.server = server
        self.eventLoopGroup = eventLoopGroup
    }

    func channelActive(context: ChannelHandlerContext) {
        if let remote = context.channel.remoteAddress {
            clientAddressString = remote.ipAddress ?? remote.description
        }
        countedActive = true
        let srv = server
        Task { await srv.incrementActiveConnections() }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if countedActive {
            countedActive = false
            let srv = server
            Task { await srv.decrementActiveConnections() }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !handlingRequest else { return }
        var buf = unwrapInboundIn(data)
        if let bytes = buf.readBytes(length: buf.readableBytes) {
            buffer.append(contentsOf: bytes)
        }

        do {
            guard let parsed = try HTTPWireParser.parseRequest(from: buffer) else {
                return
            }
            handlingRequest = true
            let request = parsed.request
            let channel = context.channel
            let clientAddr = clientAddressString
            let srv = server
            let elg = eventLoopGroup

            if request.method.uppercased() == "CONNECT" {
                handleConnectTunnel(
                    request: request,
                    channel: channel,
                    clientAddress: clientAddr,
                    server: srv,
                    eventLoopGroup: elg
                )
                return
            }

            Task {
                let response = await srv.processRequest(
                    request,
                    clientAddress: clientAddr,
                    eventLoopGroup: elg
                )
                let wire = response.serializeForClassicClient(
                    clientHTTPVersion: request.version,
                    omitBody: request.method.uppercased() == "HEAD"
                )
                channel.eventLoop.execute {
                    var outBuf = channel.allocator.buffer(capacity: wire.count)
                    outBuf.writeBytes(wire)
                    channel.writeAndFlush(outBuf).whenComplete { _ in
                        channel.close(promise: nil)
                    }
                }
            }
        } catch {
            handlingRequest = true
            let errResp = HTTPResponse.plainError(
                statusCode: 400,
                title: "Bad Request",
                message: error.localizedDescription
            )
            let wire = errResp.serializeForClassicClient()
            let ch = context.channel
            var outBuf = ch.allocator.buffer(capacity: wire.count)
            outBuf.writeBytes(wire)
            context.writeAndFlush(wrapOutboundOut(outBuf)).whenComplete { _ in
                ch.close(promise: nil)
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        httpProxyLogger.debug("HTTP proxy client error: \(error)")
        context.close(promise: nil)
    }

    /// Supports transparent HTTP CONNECT tunneling if a newer Classic browser (e.g. Classilla)
    /// explicitly requests a CONNECT tunnel.
    private func handleConnectTunnel(
        request: HTTPRequest,
        channel: Channel,
        clientAddress: String,
        server: RetroHTTPProxyServer,
        eventLoopGroup: EventLoopGroup
    ) {
        guard let endpoint = try? request.resolvedEndpoint() else {
            let err = HTTPResponse.plainError(statusCode: 400, title: "Bad Request", message: "Invalid CONNECT target")
            let wire = err.serializeForClassicClient(clientHTTPVersion: request.version)
            var out = channel.allocator.buffer(capacity: wire.count)
            out.writeBytes(wire)
            channel.writeAndFlush(out).whenComplete { _ in channel.close(promise: nil) }
            return
        }

        _ = channel.setOption(ChannelOptions.autoRead, value: false)
        let bootstrap = ClientBootstrap(group: eventLoopGroup)
            .connectTimeout(.seconds(15))
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)

        bootstrap.connect(host: endpoint.host, port: Int(endpoint.port)).whenComplete { result in
            switch result {
            case .success(let upstream):
                let okLine = "\(request.version) 200 Connection Established\r\n\r\n"
                var out = channel.allocator.buffer(capacity: okLine.utf8.count)
                out.writeString(okLine)
                channel.writeAndFlush(out).whenComplete { writeResult in
                    guard case .success = writeResult else {
                        upstream.close(promise: nil)
                        channel.close(promise: nil)
                        return
                    }
                    let clientToUpstream = ProxyByteRelayHandler(peer: upstream)
                    let upstreamToClient = ProxyByteRelayHandler(peer: channel)
                    _ = channel.pipeline.removeHandler(self).flatMap {
                        channel.pipeline.addHandler(clientToUpstream)
                    }.flatMap {
                        upstream.pipeline.addHandler(upstreamToClient)
                    }.always { _ in
                        _ = channel.setOption(ChannelOptions.autoRead, value: true)
                    }
                    server.logBuffer.append(
                        kind: .httpProxy,
                        clientAddress: clientAddress,
                        summary: "CONNECT \(endpoint.host):\(endpoint.port)",
                        status: "200 Tunnel",
                        bytesTransferred: 0
                    )
                    Task { await server.recordRequest(bytes: 0) }
                }
            case .failure(let err):
                let resp = HTTPResponse.plainError(
                    statusCode: 502,
                    title: "Bad Gateway",
                    message: "CONNECT failed: \(err.localizedDescription)",
                    clientHTTPVersion: request.version
                )
                let wire = resp.serializeForClassicClient(clientHTTPVersion: request.version)
                var out = channel.allocator.buffer(capacity: wire.count)
                out.writeBytes(wire)
                channel.writeAndFlush(out).whenComplete { _ in channel.close(promise: nil) }
                server.logBuffer.append(
                    kind: .httpProxy,
                    clientAddress: clientAddress,
                    summary: "CONNECT \(endpoint.host):\(endpoint.port)",
                    status: "502 Bad Gateway",
                    isError: true
                )
            }
        }
    }
}

// MARK: - Upstream HTTP Response Collector Handler

private final class UpstreamHTTPResponseHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let requestBytes: Data
    private let isHeadRequest: Bool
    private let maxBodyBytes: Int
    private let promise: EventLoopPromise<HTTPResponse>
    private var buffer = Data()
    private var completed = false

    init(
        requestBytes: Data,
        isHeadRequest: Bool,
        maxBodyBytes: Int,
        promise: EventLoopPromise<HTTPResponse>
    ) {
        self.requestBytes = requestBytes
        self.isHeadRequest = isHeadRequest
        self.maxBodyBytes = maxBodyBytes
        self.promise = promise
    }

    func channelActive(context: ChannelHandlerContext) {
        var out = context.channel.allocator.buffer(capacity: requestBytes.count)
        out.writeBytes(requestBytes)
        context.writeAndFlush(wrapOutboundOut(out), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !completed else { return }
        var buf = unwrapInboundIn(data)
        if let bytes = buf.readBytes(length: buf.readableBytes) {
            buffer.append(contentsOf: bytes)
        }
        tryComplete(eof: false, context: context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !completed {
            tryComplete(eof: true, context: context)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // NIOSSL may report uncleanShutdown after the full HTTP response body arrived
        if !completed && !buffer.isEmpty {
            if let resp = try? HTTPWireParser.parseResponse(
                from: buffer,
                eofReached: true,
                isHeadResponse: isHeadRequest,
                maxBodyBytes: maxBodyBytes
            ) {
                completed = true
                promise.succeed(resp)
                context.close(promise: nil)
                return
            }
        }
        if !completed {
            completed = true
            promise.fail(error)
        }
        context.close(promise: nil)
    }

    private func tryComplete(eof: Bool, context: ChannelHandlerContext) {
        do {
            if let response = try HTTPWireParser.parseResponse(
                from: buffer,
                eofReached: eof,
                isHeadResponse: isHeadRequest,
                maxBodyBytes: maxBodyBytes
            ) {
                completed = true
                promise.succeed(response)
                context.close(promise: nil)
            } else if eof {
                completed = true
                promise.fail(RetroProxyServerError.upstreamConnectionFailed("Upstream closed connection before completing response"))
            }
        } catch {
            completed = true
            promise.fail(error)
            context.close(promise: nil)
        }
    }
}

// MARK: - Bidirectional Byte Relay Helper

final class ProxyByteRelayHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let peer: Channel
    private let onBytes: (@Sendable (UInt64) -> Void)?
    private let onClose: (@Sendable () -> Void)?
    private var didNotifyClose = false

    init(
        peer: Channel,
        onBytes: (@Sendable (UInt64) -> Void)? = nil,
        onClose: (@Sendable () -> Void)? = nil
    ) {
        self.peer = peer
        self.onBytes = onBytes
        self.onClose = onClose
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buf = unwrapInboundIn(data)
        let count = UInt64(buf.readableBytes)
        if count > 0 {
            onBytes?(count)
            peer.writeAndFlush(buf, promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        notifyClosed()
        peer.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        notifyClosed()
        context.close(promise: nil)
        peer.close(promise: nil)
    }

    private func notifyClosed() {
        if !didNotifyClose {
            didNotifyClose = true
            onClose?()
        }
    }
}

#endif
