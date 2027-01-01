// LocalHTTPServer.swift
// AfterTalkMCP
//
// Optional Streamable HTTP MCP listener built on SwiftNIO (`NIOHTTP1`) and
// the official `modelcontextprotocol/swift-sdk` `StatefulHTTPServerTransport`
// and `StatelessHTTPServerTransport`.
//
// Authoritative specifications:
// - Model Context Protocol (2025-11-25 / 2026-07-28), "Streamable HTTP Transport"
// - RFC 9110: HTTP Semantics (parsed via SwiftNIO NIOHTTP1), §11 HTTP Authentication
// - RFC 6750: Bearer Token Usage, §2.1 and §3

#if !os(WASI)
import Foundation
import Logging
public import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix
import Utilities

/// SwiftNIO Streamable HTTP MCP server supporting both handshake (`Mcp-Session-Id`)
/// and stateless (`2026-07-28`) MCP clients over `http://<bindHost>:<port>/mcp`.
///
/// Every request needs `Authorization: Bearer <token>` (RFC 6750 §2.1), also on loopback: any program or
/// user account on this computer can open a loopback port, and the MCP tools can read and write files.
public actor LocalMCPHTTPServer {
    private struct SessionEntry {
        let server: Server
        let transport: StatefulHTTPServerTransport
        /// The bearer credential that opened the session; later requests must send the same one,
        /// so a client cannot reach another client's session (and its bound identity) by its ID.
        let credential: String
        var lastUsed = Date()
        var inFlight = 0
    }

    public static let defaultPort: Int = 8748
    public static let defaultMaxSessions = 64
    public static let defaultMaxConnections = 256
    fileprivate static let maxBodyBytes = 4 * 1024 * 1024

    private let bindHost: String
    private let port: Int
    private let bearerToken: String
    private let acceptsClientToken: (@Sendable (String) async -> Bool)?
    private let maxSessions: Int
    private let idleTimeout: Duration
    private let maxConnections: Int
    private let requestTimeout: Duration
    private var idleSweepTask: Task<Void, Never>?
    private let makeServer: @Sendable (String) async -> Server
    private let logger = Logger(label: "com.codebutler.aftertalk.mcp.http")

    private var group: MultiThreadedEventLoopGroup?
    private var channel: (any Channel)?
    private var statelessServer: Server?
    private var statelessTransport: StatelessHTTPServerTransport?
    private var sessions: [String: SessionEntry] = [:]
    private var pendingSessions = 0
    public private(set) var boundPort: Int = 0
    public private(set) var isRunning = false

    /// A new random bearer token: 256 bits from the system's secure generator, as 64 hexadecimal digits.
    public static func makeBearerToken() -> String {
        var rng = SystemRandomNumberGenerator()
        return (0..<4).map { _ in
            let digits = String(rng.next() as UInt64, radix: 16)
            return String(repeating: "0", count: 16 - digits.count) + digits
        }.joined()
    }

    /// - Parameters:
    ///   - bearerToken: Token that every request must carry. `start()` throws when it is empty.
    ///   - acceptsClientToken: Accepts a per-client token in place of `bearerToken`.
    ///   - maxSessions: Most handshake sessions kept at once. A new client replaces the session that has
    ///     been idle longest.
    ///   - idleTimeout: How long a session without requests or an open event stream is kept. The client
    ///     then gets `404` and starts a new session.
    ///   - maxConnections: Most open connections at once. More are closed at once.
    ///   - requestTimeout: How long a connection may take to send a request, and how long it may wait for the
    ///     next one. It is closed after that (RFC 9112 §9.5).
    public init(
        bindHost: String = "127.0.0.1",
        port: Int = LocalMCPHTTPServer.defaultPort,
        bearerToken: String,
        acceptsClientToken: (@Sendable (String) async -> Bool)? = nil,
        maxSessions: Int = LocalMCPHTTPServer.defaultMaxSessions,
        idleTimeout: Duration = .seconds(900),
        maxConnections: Int = LocalMCPHTTPServer.defaultMaxConnections,
        requestTimeout: Duration = .seconds(60),
        makeServer: @escaping @Sendable (String) async -> Server
    ) {
        self.bindHost = bindHost
        self.port = port
        self.bearerToken = bearerToken
        self.acceptsClientToken = acceptsClientToken
        self.maxSessions = max(1, maxSessions)
        self.idleTimeout = idleTimeout
        self.maxConnections = max(1, maxConnections)
        self.requestTimeout = requestTimeout
        self.makeServer = makeServer
    }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    public func start() async throws {
        guard !isRunning, !isStarting else { return }
        guard !bearerToken.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("The MCP HTTP server requires a bearer token.")
        }
        let isLoopback = bindHost == "127.0.0.1" || bindHost == "::1" || bindHost.lowercased() == "localhost"

        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        var statelessValidators: [any HTTPRequestValidator] = [
            AcceptHeaderValidator(mode: .requiresJSON),
            ContentTypeValidator(),
            ProtocolVersionValidator(),
        ]
        if isLoopback && port > 0 {
            statelessValidators.insert(OriginValidator.localhost(port: port), at: 0)
        }
        let stateless = StatelessHTTPServerTransport(validators: statelessValidators)
        let sServer = await makeServer("HTTP \(bindHost):\(port)")
        guard lifecycleGeneration == gen else {
            throw CancellationError()
        }
        try await sServer.start(transport: stateless)
        guard lifecycleGeneration == gen else {
            await sServer.stop()
            throw CancellationError()
        }

        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let hostRef = self
        let limiter = ConnectionLimiter(limit: maxConnections)
        let requestTimeout = TimeAmount(requestTimeout)
        let bootstrap = ServerBootstrap(group: elg)
            .serverChannelOption(ChannelOptions.backlog, value: 64)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                guard limiter.acquire() else { return channel.close() }
                channel.closeFuture.whenComplete { _ in limiter.release() }
                return channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(MCPNIOHTTPHandler(server: hostRef, requestTimeout: requestTimeout))
                }
            }

        do {
            let boundChannel = try await bootstrap.bind(host: bindHost, port: port).get()
            guard lifecycleGeneration == gen else {
                try? await boundChannel.close().get()
                await sServer.stop()
                try? await elg.shutdownGracefully()
                throw CancellationError()
            }
            self.statelessTransport = stateless
            self.statelessServer = sServer
            self.group = elg
            self.channel = boundChannel
            self.boundPort = boundChannel.localAddress?.port ?? port
            self.isRunning = true
            startIdleSweep()
            logger.info("AfterTalk MCP HTTP listening on http://\(bindHost):\(boundPort)/mcp")
        } catch {
            await sServer.stop()
            try? await elg.shutdownGracefully()
            throw error
        }
    }

    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning || channel != nil || statelessServer != nil || group != nil else { return }
        isRunning = false
        idleSweepTask?.cancel()
        idleSweepTask = nil
        if let ch = channel {
            try? await ch.close().get()
            channel = nil
        }
        for (_, s) in sessions {
            await s.server.stop()
        }
        sessions.removeAll()
        if let s = statelessServer {
            await s.stop()
            statelessServer = nil
            statelessTransport = nil
        }
        if let g = group {
            try? await g.shutdownGracefully()
            group = nil
        }
        boundPort = 0
    }

    fileprivate func handleHTTPRequest(_ request: HTTPRequest, path: String) async -> HTTPResponse {
        // Checked before the path, so that a caller without the token learns nothing about the server.
        let authorization = request.value(forHeader: "Authorization")
        var authorized = Self.isAuthorized(authorization, token: bearerToken)
        if !authorized, let acceptsClientToken, let token = Self.bearerCredential(authorization) {
            authorized = await acceptsClientToken(token)
        }
        guard authorized else {
            // RFC 9110 §15.5.2: a 401 response carries a challenge.
            return .error(
                statusCode: 401,
                .invalidRequest("Unauthorized. Send the header 'Authorization: Bearer <token>'."),
                headers: ["WWW-Authenticate": "Bearer"]
            )
        }

        let cleanPath = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        guard cleanPath == "/mcp" || cleanPath == "/mcp/" else {
            return .error(statusCode: 404, .invalidRequest("Endpoint not found. Use /mcp."))
        }

        if request.statelessProtocolVersion != nil, let stateless = statelessTransport {
            return await stateless.handleRequest(request)
        }

        if let id = request.value(forHeader: HTTPHeaderName.sessionID) {
            guard var entry = sessions[id],
                  constantTimeEqual(entry.credential.utf8, (Self.bearerCredential(authorization) ?? "").utf8)
            else {
                return .error(statusCode: 404, .invalidRequest("Session not found"))
            }
            entry.lastUsed = Date()
            entry.inFlight += 1
            sessions[id] = entry
            let response = await entry.transport.handleRequest(request)
            if request.method == "DELETE", response.statusCode == 200 {
                await closeSession(id)
                return response
            }
            return tracked(response) { await self.finishInFlight(id) }
        }

        guard request.method == "POST", Self.isInitialize(request.body) else {
            return .error(statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first."))
        }
        if sessions.count + pendingSessions >= maxSessions {
            await closeLongestIdleSession()
        }
        guard sessions.count + pendingSessions < maxSessions else {
            return .error(statusCode: 503, .internalError("Too many MCP HTTP sessions."))
        }

        pendingSessions += 1
        defer { pendingSessions -= 1 }

        let isLoopback = bindHost == "127.0.0.1" || bindHost == "::1" || bindHost.lowercased() == "localhost"
        var validators: [any HTTPRequestValidator] = [
            AcceptHeaderValidator(mode: .requiresEventStream),
            ContentTypeValidator(),
            ProtocolVersionValidator(),
            SessionValidator(),
        ]
        if isLoopback && boundPort > 0 {
            validators.insert(OriginValidator.localhost(port: boundPort), at: 0)
        }

        let gen = lifecycleGeneration
        let transport = StatefulHTTPServerTransport(validators: validators)
        let server = await makeServer("HTTP \(bindHost):\(boundPort)")
        guard isRunning, lifecycleGeneration == gen else {
            return .error(statusCode: 503, .internalError("Server is shutting down."))
        }
        do {
            try await server.start(transport: transport)
        } catch {
            return .error(statusCode: 500, .internalError("\(error)"))
        }

        let response = await transport.handleRequest(request)
        guard isRunning, lifecycleGeneration == gen else {
            await server.stop()
            return .error(statusCode: 503, .internalError("Server is shutting down."))
        }
        if let id = response.headers[HTTPHeaderName.sessionID], case .stream = response.body {
            sessions[id] = SessionEntry(
                server: server,
                transport: transport,
                credential: Self.bearerCredential(authorization) ?? "",
                inFlight: 1
            )
            return tracked(response) { await self.finishInFlight(id) }
        }
        await server.stop()
        return response
    }

    private func finishInFlight(_ id: String) {
        if var entry = sessions[id] {
            entry.inFlight = max(0, entry.inFlight - 1)
            entry.lastUsed = Date()
            sessions[id] = entry
        }
    }

    /// Closes sessions that nobody has used for `idleTimeout`. Clients often exit without `DELETE`.
    private func startIdleSweep() {
        let interval = max(.milliseconds(50), min(.seconds(60), idleTimeout / 4))
        idleSweepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.closeIdleSessions()
            }
        }
    }

    private func closeIdleSessions() async {
        let limit = Double(idleTimeout.components.seconds) + Double(idleTimeout.components.attoseconds) / 1e18
        let now = Date()
        let expired = sessions.filter { $0.value.inFlight == 0 && now.timeIntervalSince($0.value.lastUsed) >= limit }
        for id in expired.keys {
            await closeSession(id)
        }
    }

    private func closeLongestIdleSession() async {
        let idle = sessions.filter { $0.value.inFlight == 0 }
        if let oldest = idle.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            await closeSession(oldest.key)
        }
    }

    private func closeSession(_ id: String) async {
        if let entry = sessions.removeValue(forKey: id) {
            await entry.server.stop()
        }
    }

    private nonisolated func tracked(
        _ response: HTTPResponse,
        onEnd: @escaping @Sendable () async -> Void
    ) -> HTTPResponse {
        guard case .stream(let events) = response.body else {
            Task { await onEnd() }
            return response
        }
        let wrapped = AsyncThrowingStream<Data, any Swift.Error> { continuation in
            let task = Task {
                do {
                    for try await chunk in events {
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                await onEnd()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return HTTPResponse(statusCode: response.statusCode, headers: response.headers, body: .stream(wrapped))
    }

    private static func isInitialize(_ body: Data?) -> Bool {
        guard let body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return false
        }
        return obj["method"] as? String == "initialize"
    }

    /// Whether an `Authorization` header value carries `token`. The scheme name ignores case (RFC 9110 §11.1).
    /// The credential of an `Authorization: Bearer` header, if it has one.
    public static func bearerCredential(_ header: String?) -> String? {
        let scheme = "Bearer "
        guard let header, header.prefix(scheme.count).lowercased() == scheme.lowercased() else { return nil }
        let token = header.dropFirst(scheme.count).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    private static func isAuthorized(_ header: String?, token: String) -> Bool {
        let scheme = "Bearer "
        guard let header, header.prefix(scheme.count).lowercased() == scheme.lowercased() else { return false }
        return constantTimeEqual(header.dropFirst(scheme.count).utf8, token.utf8)
    }
}

/// NIO HTTP/1.1 channel handler forwarding requests to ``LocalMCPHTTPServer``.
private final class MCPNIOHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let server: LocalMCPHTTPServer
    private var requestHead: HTTPRequestHead?
    private var body = Data()
    private var isBodyTooLarge = false
    private let requestTimeout: TimeAmount
    /// Closes the connection when no complete request arrives. `nil` while a request is answered, which
    /// may take long: an event stream stays open.
    private var requestDeadline: Scheduled<Void>?
    /// Counts the requests. The next one can arrive before the task of the one before it has ended.
    private var requestNumber = 0

    init(server: LocalMCPHTTPServer, requestTimeout: TimeAmount) {
        self.server = server
        self.requestTimeout = requestTimeout
    }

    func handlerAdded(context: ChannelHandlerContext) {
        waitForRequest(on: context.channel)
    }

    func channelInactive(context: ChannelHandlerContext) {
        requestDeadline?.cancel()
        context.fireChannelInactive()
    }

    private func waitForRequest(on channel: any Channel) {
        requestDeadline?.cancel()
        requestDeadline = channel.eventLoop.scheduleTask(in: requestTimeout) {
            channel.close(promise: nil)
        }
    }

    /// Runs `answer`, then waits for the next request.
    private func respond(on channel: any Channel, _ answer: @escaping @Sendable () async -> Void) {
        requestDeadline?.cancel()
        requestDeadline = nil
        requestNumber += 1
        let number = requestNumber
        Task {
            await answer()
            channel.eventLoop.execute {
                if channel.isActive, number == self.requestNumber { self.waitForRequest(on: channel) }
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            requestHead = head
            body.removeAll(keepingCapacity: true)
            isBodyTooLarge = false
        case .body(var buffer):
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                if isBodyTooLarge || body.count + bytes.count > LocalMCPHTTPServer.maxBodyBytes {
                    isBodyTooLarge = true
                    body.removeAll(keepingCapacity: false)
                } else {
                    body.append(contentsOf: bytes)
                }
            }
        case .end:
            guard let head = requestHead else { return }
            let capturedBody = body
            requestHead = nil
            if isBodyTooLarge {
                let channel = context.channel
                respond(on: channel) {
                    await Self.writeResponse(
                        .error(statusCode: 413, .invalidRequest("Request body exceeds \(LocalMCPHTTPServer.maxBodyBytes) bytes.")),
                        to: channel,
                        version: head.version
                    )
                }
                return
            }
            body.removeAll(keepingCapacity: false)

            var headers: [String: String] = [:]
            for (name, value) in head.headers {
                headers[name] = value
            }
            let mcpReq = HTTPRequest(
                method: head.method.rawValue,
                headers: headers,
                body: capturedBody.isEmpty ? nil : capturedBody
            )
            let channel = context.channel
            let uri = head.uri
            let srv = server

            respond(on: channel) {
                let response = await srv.handleHTTPRequest(mcpReq, path: uri)
                await Self.writeResponse(response, to: channel, version: head.version)
            }
        }
    }

    private static func writeResponse(_ response: HTTPResponse, to channel: any Channel, version: HTTPVersion) async {
        var nioHeaders = HTTPHeaders()
        for (k, v) in response.headers {
            nioHeaders.add(name: k, value: v)
        }

        switch response.body {
        case .empty:
            nioHeaders.replaceOrAdd(name: "Content-Length", value: "0")
            let head = HTTPResponseHead(version: version, status: HTTPResponseStatus(statusCode: response.statusCode), headers: nioHeaders)
            try? await channel.eventLoop.submit {
                channel.write(HTTPServerResponsePart.head(head), promise: nil)
                channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
            }.get()

        case .data(let data):
            nioHeaders.replaceOrAdd(name: "Content-Length", value: "\(data.count)")
            let head = HTTPResponseHead(version: version, status: HTTPResponseStatus(statusCode: response.statusCode), headers: nioHeaders)
            var buf = channel.allocator.buffer(capacity: data.count)
            buf.writeBytes(data)
            let immutableBuf = buf
            try? await channel.eventLoop.submit {
                channel.write(HTTPServerResponsePart.head(head), promise: nil)
                channel.write(HTTPServerResponsePart.body(.byteBuffer(immutableBuf)), promise: nil)
                channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
            }.get()

        case .stream(let stream):
            nioHeaders.replaceOrAdd(name: "Transfer-Encoding", value: "chunked")
            let head = HTTPResponseHead(version: version, status: HTTPResponseStatus(statusCode: response.statusCode), headers: nioHeaders)
            try? await channel.eventLoop.submit {
                channel.writeAndFlush(HTTPServerResponsePart.head(head), promise: nil)
            }.get()
            // An idle event stream writes nothing, so a client that went away is only noticed through
            // `closeFuture`. Ending the stream lets the session become idle.
            let pump = Task {
                for try await chunk in stream {
                    var buf = channel.allocator.buffer(capacity: chunk.count)
                    buf.writeBytes(chunk)
                    let immutableBuf = buf
                    // Wait until the bytes are with the system, so a slow reader does not fill memory.
                    try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(immutableBuf))).get()
                }
            }
            channel.closeFuture.whenComplete { _ in pump.cancel() }
            _ = await pump.result
            try? await channel.eventLoop.submit {
                channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
            }.get()
        }
    }
}
#endif
