// LocalHTTPServer.swift
// AfterTalkMCP
//
// Optional Streamable HTTP MCP listener built on SwiftNIO (`NIOHTTP1`) and
// the official `modelcontextprotocol/swift-sdk` `StatefulHTTPServerTransport`
// and `StatelessHTTPServerTransport`.
//
// Authoritative specifications:
// - Model Context Protocol (2025-11-25 / 2026-07-28), "Streamable HTTP Transport"
// - RFC 9110: HTTP Semantics (parsed via SwiftNIO NIOHTTP1)

#if !os(WASI)
import Foundation
import Logging
public import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix

/// SwiftNIO Streamable HTTP MCP server supporting both handshake (`Mcp-Session-Id`)
/// and stateless (`2026-07-28`) MCP clients over `http://<bindHost>:<port>/mcp`.
public actor LocalMCPHTTPServer {
    private struct SessionEntry {
        let server: Server
        let transport: StatefulHTTPServerTransport
        var lastUsed = Date()
        var inFlight = 0
    }

    public static let defaultPort: Int = 8748
    private static let maxSessions = 64
    private static let maxBodyBytes = 4 * 1024 * 1024

    private let bindHost: String
    private let port: Int
    private let bearerToken: String?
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

    public init(
        bindHost: String = "127.0.0.1",
        port: Int = LocalMCPHTTPServer.defaultPort,
        bearerToken: String? = nil,
        makeServer: @escaping @Sendable (String) async -> Server
    ) {
        self.bindHost = bindHost
        self.port = port
        self.bearerToken = bearerToken
        self.makeServer = makeServer
    }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    public func start() async throws {
        guard !isRunning, !isStarting else { return }
        let isLoopback = bindHost == "127.0.0.1" || bindHost == "::1" || bindHost.lowercased() == "localhost"
        if !isLoopback && (bearerToken == nil || bearerToken!.isEmpty) {
            throw AfterTalkMCPError.invalidArgument(
                "Binding MCP HTTP to non-loopback address '\(bindHost)' requires a bearer token."
            )
        }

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
        let bootstrap = ServerBootstrap(group: elg)
            .serverChannelOption(ChannelOptions.backlog, value: 64)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(MCPNIOHTTPHandler(server: hostRef))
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
        // Constant-time bearer token check when configured
        if let expected = bearerToken, !expected.isEmpty {
            let authHeader = request.value(forHeader: "Authorization") ?? ""
            guard authHeader.hasPrefix("Bearer "),
                  Self.constantTimeEquals(String(authHeader.dropFirst(7)), expected) else {
                return .error(statusCode: 401, .invalidRequest("Unauthorized"))
            }
        }

        let cleanPath = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        guard cleanPath == "/mcp" || cleanPath == "/mcp/" else {
            return .error(statusCode: 404, .invalidRequest("Endpoint not found. Use /mcp."))
        }

        if request.statelessProtocolVersion != nil, let stateless = statelessTransport {
            return await stateless.handleRequest(request)
        }

        if let id = request.value(forHeader: HTTPHeaderName.sessionID) {
            guard var entry = sessions[id] else {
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
        guard sessions.count + pendingSessions < Self.maxSessions else {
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
            sessions[id] = SessionEntry(server: server, transport: transport, inFlight: 1)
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

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

/// NIO HTTP/1.1 channel handler forwarding requests to ``LocalMCPHTTPServer``.
private final class MCPNIOHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let server: LocalMCPHTTPServer
    private var requestHead: HTTPRequestHead?
    private var body = Data()

    init(server: LocalMCPHTTPServer) {
        self.server = server
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            requestHead = head
            body.removeAll(keepingCapacity: true)
        case .body(var buffer):
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                if body.count + bytes.count <= 4 * 1024 * 1024 {
                    body.append(contentsOf: bytes)
                }
            }
        case .end:
            guard let head = requestHead else { return }
            let capturedBody = body
            requestHead = nil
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

            Task {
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
            do {
                for try await chunk in stream {
                    var buf = channel.allocator.buffer(capacity: chunk.count)
                    buf.writeBytes(chunk)
                    let immutableBuf = buf
                    try await channel.eventLoop.submit {
                        channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(immutableBuf)), promise: nil)
                    }.get()
                }
            } catch {}
            try? await channel.eventLoop.submit {
                channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
            }.get()
        }
    }
}
#endif
