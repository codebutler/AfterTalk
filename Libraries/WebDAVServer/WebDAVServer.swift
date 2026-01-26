// WebDAVServer.swift
// WebDAVServer
//
// WebDAV server using SwiftNIO HTTP

import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import Logging

/// Configuration for the WebDAV server
public struct WebDAVServerConfig: Sendable {
    /// Port for the WebDAV server (default: 8080)
    public var port: UInt16 = 8080

    /// Host to bind to (default: 0.0.0.0)
    public var host: String = "0.0.0.0"

    public init() {}

    public init(port: UInt16 = 8080, host: String = "0.0.0.0") {
        self.port = port
        self.host = host
    }
}

/// WebDAV server that proxies to a backend storage
public actor WebDAVServer {
    private let logger = Logger(label: "com.codebutler.aftertalk.webdav")

    private let config: WebDAVServerConfig
    private let eventLoopGroup: MultiThreadedEventLoopGroup
    private var channel: Channel?
    private var backend: WebDAVBackend?

    public init(config: WebDAVServerConfig = WebDAVServerConfig()) {
        self.config = config
        self.eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
    }

    /// Set the backend storage
    public func setBackend(_ backend: WebDAVBackend) {
        self.backend = backend
    }

    /// Start the WebDAV server
    public func start() async throws {
        guard let backend = backend else {
            throw WebDAVError.noBackend
        }

        logger.info("Starting WebDAV server on \(config.host):\(config.port)...")

        // Determine the server host for lock/property URLs
        let serverHost = config.host == "0.0.0.0" ? "localhost:\(config.port)" : "\(config.host):\(config.port)"
        let handler = WebDAVHandler(backend: backend, serverHost: serverHost)

        let bootstrap = ServerBootstrap(group: eventLoopGroup)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(WebDAVChannelHandler(handler: handler))
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)

        channel = try await bootstrap.bind(host: config.host, port: Int(config.port)).get()
        logger.info("WebDAV server listening on http://\(config.host):\(config.port)/")
    }

    /// Stop the WebDAV server
    public func stop() async throws {
        logger.info("Stopping WebDAV server...")

        try await channel?.close()
        channel = nil

        try await eventLoopGroup.shutdownGracefully()

        logger.info("WebDAV server stopped")
    }

    /// Run the server until interrupted
    public func run() async throws {
        try await start()

        // Wait for signal
        let signalSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        signal(SIGINT, SIG_IGN)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            signalSource.setEventHandler {
                signalSource.cancel()
                continuation.resume()
            }
            signalSource.resume()
        }

        try await stop()
    }
}

/// Errors that can occur in WebDAV operations
public enum WebDAVError: Error {
    case noBackend
    case notFound
    case methodNotAllowed
    case conflict
    case preconditionFailed
    case insufficientStorage
    case locked
    case badRequest
    case forbidden
    case unauthorized
    case internalError(String)
}

/// Channel handler that bridges NIO HTTP to WebDAV handler
final class WebDAVChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let logger = Logger(label: "com.codebutler.aftertalk.webdav.channel")
    private let handler: WebDAVHandler

    // Request accumulation
    private var requestHead: HTTPRequestHead?
    private var requestBody: ByteBuffer?

    init(handler: WebDAVHandler) {
        self.handler = handler
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)

        switch part {
        case .head(let head):
            requestHead = head
            requestBody = context.channel.allocator.buffer(capacity: 0)

        case .body(var body):
            requestBody?.writeBuffer(&body)

        case .end:
            guard let head = requestHead else { return }
            let body = requestBody ?? context.channel.allocator.buffer(capacity: 0)

            // Capture channel (Sendable) instead of context
            let channel = context.channel

            Task {
                let response = await self.handler.handle(request: head, body: body)
                channel.eventLoop.execute {
                    self.writeResponse(channel: channel, response: response)
                }
            }

            requestHead = nil
            requestBody = nil
        }
    }

    private func writeResponse(channel: Channel, response: WebDAVResponse) {
        var headers = HTTPHeaders()
        for (name, value) in response.headers {
            headers.add(name: name, value: value)
        }

        // Set Content-Length if not already present (e.g., for HEAD responses)
        if !headers.contains(name: "Content-Length") {
            let bodyLength = response.body?.readableBytes ?? 0
            headers.add(name: "Content-Length", value: "\(bodyLength)")
        }

        // Keep-alive for HTTP/1.1
        headers.add(name: "Connection", value: "keep-alive")

        let head = HTTPResponseHead(version: .http1_1, status: response.status, headers: headers)
        channel.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)

        if let body = response.body, body.readableBytes > 0 {
            channel.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(body))), promise: nil)
        }

        channel.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.error("WebDAV channel error: \(error)")
        context.close(promise: nil)
    }
}
