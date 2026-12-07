// WebDAVServer.swift
// WebDAVServer
//
// WebDAV server using SwiftNIO HTTP

import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOConcurrencyHelpers
import Logging

/// Configuration for the WebDAV server
public struct WebDAVServerConfig: Sendable {
    /// Port for the WebDAV server (default: 8080)
    public var port: UInt16 = 8080

    /// Host to bind to (default: 127.0.0.1 — loopback only for security)
    public var host: String = "127.0.0.1"

    /// Maximum allowed HTTP request body size in bytes (default: 64 MiB)
    public var maxRequestBodySize: Int = 64 * 1024 * 1024

    public init() {}

    public init(
        port: UInt16 = 8080,
        host: String = "127.0.0.1",
        maxRequestBodySize: Int = 64 * 1024 * 1024
    ) {
        self.port = port
        self.host = host
        self.maxRequestBodySize = max(1024, maxRequestBodySize)
    }
}

/// Thread-safe registry of active client channels for clean server shutdown
private final class ActiveChannelRegistry: @unchecked Sendable {
    private let lock = NIOLock()
    private var channels: [ObjectIdentifier: Channel] = [:]

    func add(_ channel: Channel) {
        let id = ObjectIdentifier(channel)
        lock.withLock { channels[id] = channel }
        channel.closeFuture.whenComplete { [weak self] _ in
            self?.remove(id)
        }
    }

    private func remove(_ id: ObjectIdentifier) {
        lock.withLock { _ = channels.removeValue(forKey: id) }
    }

    func closeAll() async {
        let current = lock.withLock { () -> [Channel] in
            let list = Array(channels.values)
            channels.removeAll()
            return list
        }
        for ch in current {
            try? await ch.close()
        }
    }
}

/// WebDAV server that proxies to a backend storage
public actor WebDAVServer {
    private let logger = Logger(label: "com.codebutler.aftertalk.webdav")

    private let config: WebDAVServerConfig
    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var channel: Channel?
    private var backend: WebDAVBackend?
    private let activeChannels = ActiveChannelRegistry()

    /// Bound port after `start()` succeeds
    public private(set) var boundPort: UInt16?

    public init(config: WebDAVServerConfig = WebDAVServerConfig()) {
        self.config = config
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
        guard channel == nil else {
            return
        }

        logger.info("Starting WebDAV server on \(config.host):\(config.port)...")

        let group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
        self.eventLoopGroup = group

        let serverHost = config.host == "0.0.0.0" ? "localhost:\(config.port)" : "\(config.host):\(config.port)"
        let handler = WebDAVHandler(backend: backend, serverHost: serverHost)
        let maxBodySize = config.maxRequestBodySize
        let registry = self.activeChannels

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                registry.add(channel)
                return channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(
                            WebDAVChannelHandler(handler: handler, maxRequestBodySize: maxBodySize)
                        )
                    }
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)

        do {
            let bound = try await bootstrap.bind(host: config.host, port: Int(config.port)).get()
            self.channel = bound
            if let port = bound.localAddress?.port {
                self.boundPort = UInt16(port)
            } else {
                self.boundPort = config.port
            }
            logger.info("WebDAV server listening on http://\(config.host):\(boundPort ?? config.port)/")
        } catch {
            self.eventLoopGroup = nil
            try? await group.shutdownGracefully()
            throw error
        }
    }

    /// Stop the WebDAV server
    public func stop() async throws {
        logger.info("Stopping WebDAV server...")

        if let ch = channel {
            channel = nil
            try? await ch.close()
        }
        await activeChannels.closeAll()

        if let group = eventLoopGroup {
            eventLoopGroup = nil
            try await group.shutdownGracefully()
        }

        boundPort = nil
        logger.info("WebDAV server stopped")
    }

    /// Run the server until SIGINT or SIGTERM is received
    public func run() async throws {
        try await start()

        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let resumed = NIOLockedValueBox(false)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let trigger: @Sendable () -> Void = {
                let shouldResume = resumed.withLockedValue { alreadyResumed -> Bool in
                    if alreadyResumed { return false }
                    alreadyResumed = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }
            sigInt.setEventHandler(handler: trigger)
            sigTerm.setEventHandler(handler: trigger)
            sigInt.resume()
            sigTerm.resume()
        }

        sigInt.cancel()
        sigTerm.cancel()
        signal(SIGINT, SIG_DFL)
        signal(SIGTERM, SIG_DFL)

        try await stop()
    }
}

/// Errors that can occur in WebDAV operations
public enum WebDAVError: Error, Sendable {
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
    case payloadTooLarge
    case internalError(String)
}

/// Channel handler that bridges NIO HTTP to WebDAV handler with pre-auth body limits & serial processing
final class WebDAVChannelHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let logger = Logger(label: "com.codebutler.aftertalk.webdav.channel")
    private let handler: WebDAVHandler
    private let maxRequestBodySize: Int

    private var requestHead: HTTPRequestHead?
    private var requestBody: ByteBuffer?
    private var bodyRejected: Bool = false

    private var requestContinuation: AsyncStream<(HTTPRequestHead, ByteBuffer, Channel)>.Continuation?
    private var consumerTask: Task<Void, Never>?

    init(handler: WebDAVHandler, maxRequestBodySize: Int = 64 * 1024 * 1024) {
        self.handler = handler
        self.maxRequestBodySize = maxRequestBodySize
    }

    func channelActive(context: ChannelHandlerContext) {
        let (stream, cont) = AsyncStream<(HTTPRequestHead, ByteBuffer, Channel)>.makeStream(bufferingPolicy: .bufferingNewest(16))
        self.requestContinuation = cont
        self.consumerTask = Self.makeConsumerTask(stream: stream, handler: self.handler)
    }

    private static func makeConsumerTask(
        stream: AsyncStream<(HTTPRequestHead, ByteBuffer, Channel)>,
        handler: WebDAVHandler
    ) -> Task<Void, Never> {
        Task {
            for await (head, body, channel) in stream {
                let response = await handler.handle(request: head, body: body)
                let keepAlive = head.isKeepAlive
                channel.eventLoop.execute {
                    Self.writeResponse(channel: channel, response: response, keepAlive: keepAlive)
                }
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        requestContinuation?.finish()
        requestContinuation = nil
        consumerTask?.cancel()
        consumerTask = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)

        switch part {
        case .head(let head):
            bodyRejected = false
            requestHead = head

            // Reject oversized Content-Length BEFORE buffering anything (pre-auth DoS protection)
            if let clStr = head.headers.first(name: "Content-Length"),
               let cl = Int(clStr.trimmingCharacters(in: .whitespaces)),
               cl > maxRequestBodySize {
                bodyRejected = true
                requestHead = nil
                requestBody = nil
                Self.writeResponse(
                    channel: context.channel,
                    response: WebDAVResponse(status: .payloadTooLarge),
                    keepAlive: false
                )
                return
            }

            // Honor Expect: 100-continue when request is within size limits
            if let expect = head.headers.first(name: "Expect"),
               expect.lowercased().contains("100-continue") {
                let contHead = HTTPResponseHead(version: head.version, status: .continue)
                context.writeAndFlush(wrapOutboundOut(.head(contHead)), promise: nil)
            }

            requestBody = context.channel.allocator.buffer(capacity: 0)

        case .body(var body):
            guard !bodyRejected, requestHead != nil else { return }
            let currentSize = requestBody?.readableBytes ?? 0
            if body.readableBytes > maxRequestBodySize - currentSize {
                bodyRejected = true
                requestHead = nil
                requestBody = nil
                Self.writeResponse(
                    channel: context.channel,
                    response: WebDAVResponse(status: .payloadTooLarge),
                    keepAlive: false
                )
                return
            }
            requestBody?.writeBuffer(&body)

        case .end:
            if bodyRejected {
                bodyRejected = false
                return
            }
            guard let head = requestHead else { return }
            let body = requestBody ?? context.channel.allocator.buffer(capacity: 0)
            requestHead = nil
            requestBody = nil

            requestContinuation?.yield((head, body, context.channel))
        }
    }

    private static func writeResponse(channel: Channel, response: WebDAVResponse, keepAlive: Bool) {
        var headers = HTTPHeaders()
        for (name, value) in response.headers {
            headers.add(name: name, value: value)
        }

        // Per RFC 7230 Section 3.3.2: MUST NOT send Content-Length in 204 No Content or 304 Not Modified
        let statusCode = response.status.code
        let forbidContentLength = (statusCode == 204 || statusCode == 304 || (statusCode >= 100 && statusCode < 200))
        if forbidContentLength {
            headers.remove(name: "Content-Length")
        } else if !headers.contains(name: "Content-Length") {
            let bodyLength = response.body?.readableBytes ?? 0
            headers.add(name: "Content-Length", value: "\(bodyLength)")
        }

        if !headers.contains(name: "Connection") {
            headers.add(name: "Connection", value: keepAlive ? "keep-alive" : "close")
        }

        let head = HTTPResponseHead(version: .http1_1, status: response.status, headers: headers)
        channel.write(HTTPServerResponsePart.head(head), promise: nil)

        if !forbidContentLength, let body = response.body, body.readableBytes > 0 {
            channel.write(HTTPServerResponsePart.body(.byteBuffer(body)), promise: nil)
        }

        let endFuture = channel.writeAndFlush(HTTPServerResponsePart.end(nil))
        if !keepAlive {
            endFuture.whenComplete { _ in
                channel.close(promise: nil)
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.error("WebDAV channel error: \(error)")
        context.close(promise: nil)
    }
}
