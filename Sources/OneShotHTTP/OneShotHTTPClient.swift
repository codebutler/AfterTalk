// OneShotHTTPClient.swift
// OneShotHTTP
//
// Sends one HTTP/1.1 request over SwiftNIO and NIOSSL. Used where FoundationNetworking is not
// wanted: it needs libcurl at run time, and the Linux release binaries are static.
//
// - RFC 9110: HTTP semantics
// - RFC 9112: HTTP/1.1 messages
// - RFC 6066 §3: TLS server name indication

#if !os(WASI)
public import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import HybridCrypto

/// Sends single HTTP(S) requests, each on a connection of its own. Does not follow redirects.
public enum OneShotHTTPClient {
    /// Request methods the callers need (RFC 9110 §9.3).
    public enum Method: Sendable {
        case get
        case post
    }

    /// What to do with the response body.
    public enum BodyPolicy: Sendable, Equatable {
        /// Read and drop it. The status alone then makes a complete response.
        case discard
        /// Keep it, and fail with ``Failure/responseTooLarge`` past this many bytes.
        case keep(maxBytes: Int)
    }

    /// Response to one request.
    public struct Response: Sendable, Equatable {
        /// Status code (RFC 9110 §15).
        public let status: Int
        /// `Location` header, for redirects (RFC 9110 §10.2.2).
        public let location: String?
        /// Body, empty with ``BodyPolicy/discard``.
        public let body: Data
    }

    /// Why no response arrived.
    public enum Failure: Error, Sendable, Equatable, LocalizedError {
        /// The URL is not `http` or `https`, or names no host.
        case invalidURL(String)
        /// The connection or the response took longer than the timeout.
        case timedOut
        /// The body exceeded the limit in ``BodyPolicy/keep(maxBytes:)``.
        case responseTooLarge
        /// The server closed the connection before the response was complete.
        case connectionClosed
        /// Connecting, TLS or HTTP parsing failed.
        case transport(String)

        public var errorDescription: String? {
            switch self {
            case .invalidURL(let url): return "Invalid URL: \(url)"
            case .timedOut: return "The request timed out."
            case .responseTooLarge: return "The response is too large."
            case .connectionClosed: return "The connection closed before the response was complete."
            case .transport(let message): return message
            }
        }
    }

    /// Send one request and wait for its response. Throws only ``Failure``.
    ///
    /// `Host`, `Content-Length` (with a body), `User-Agent` and `Connection: close` are added to
    /// `headers`.
    ///
    /// - Parameter timeoutSeconds: Limit for connecting, and again for the response.
    public static func send(
        _ method: Method,
        to url: URL,
        headers: [(name: String, value: String)] = [],
        body: Data? = nil,
        timeoutSeconds: Int,
        responseBody: BodyPolicy
    ) async throws(Failure) -> Response {
        let target = try Target(url)
        var fields = HTTPHeaders([("Host", target.hostHeader)])
        for header in headers { fields.add(name: header.name, value: header.value) }
        if let body { fields.add(name: "Content-Length", value: "\(body.count)") }
        fields.add(name: "User-Agent", value: "AfterTalk")
        // One request per connection (RFC 9112 §9.6).
        fields.add(name: "Connection", value: "close")
        let head = HTTPRequestHead(
            version: .http1_1, method: method == .post ? .POST : .GET, uri: target.requestTarget, headers: fields
        )
        let timeout = TimeAmount.seconds(Int64(max(1, timeoutSeconds)))

        do {
            let sslContext = target.usesTLS
                ? try NIOSSLContext(configuration: TLSConfiguration.makeHybridClientConfiguration())
                : nil
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(timeout)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        if let sslContext {
                            try channel.pipeline.syncOperations.addHandler(
                                NIOSSLClientHandler(context: sslContext, serverHostname: target.serverName)
                            )
                        }
                        try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    }
                }
                .connect(host: target.host, port: target.port)
                .get()
            return try await channel.eventLoop.flatSubmit {
                let exchange = Exchange(
                    head: head, body: body, policy: responseBody, timeout: timeout,
                    promise: channel.eventLoop.makePromise(of: Response.self)
                )
                do {
                    try channel.pipeline.syncOperations.addHandler(exchange)
                } catch {
                    exchange.finish(.failure(.connectionClosed))
                }
                return exchange.promise.futureResult
            }.get()
        } catch let failure as Failure {
            throw failure
        } catch ChannelError.connectTimeout {
            throw .timedOut
        } catch {
            throw .transport(error.localizedDescription)
        }
    }

    /// Where a URL points, split into what connecting, TLS and HTTP each need.
    struct Target: Sendable, Equatable {
        let usesTLS: Bool
        /// Host without the brackets of an IPv6 literal.
        let host: String
        let port: Int
        /// `Host` value. Names the port only when it is not the scheme's default (RFC 9110 §7.2).
        let hostHeader: String
        /// Origin form: absolute path and query, still percent-encoded (RFC 9112 §3.2.1).
        let requestTarget: String
        /// TLS server name, nil for an IP address, which must not be sent (RFC 6066 §3).
        let serverName: String?

        init(_ url: URL) throws(Failure) {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
                  let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  // `host` would decode an internationalized name, which DNS and TLS need in ASCII (RFC 5890).
                  let urlHost = parts.encodedHost, !urlHost.isEmpty else {
                throw .invalidURL(url.absoluteString)
            }
            usesTLS = scheme == "https"
            let defaultPort = usesTLS ? 443 : 80
            let isBracketed = urlHost.hasPrefix("[") && urlHost.hasSuffix("]")
            host = isBracketed ? String(urlHost.dropFirst().dropLast()) : urlHost
            port = parts.port ?? defaultPort
            // An IPv6 literal is bracketed in the authority (RFC 3986 §3.2.2).
            let headerHost = host.contains(":") ? "[\(host)]" : host
            hostHeader = port == defaultPort ? headerHost : "\(headerHost):\(port)"
            let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
            let query = parts.percentEncodedQuery ?? ""
            requestTarget = query.isEmpty ? path : "\(path)?\(query)"
            serverName = (try? SocketAddress(ipAddress: host, port: 0)) == nil ? host : nil
        }
    }
}

/// Sends the request on a connected channel and collects the response. Used only on the
/// channel's event loop, which is why `@unchecked Sendable` is safe.
private final class Exchange: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    let promise: EventLoopPromise<OneShotHTTPClient.Response>
    private let head: HTTPRequestHead
    private let requestBody: Data?
    private let policy: OneShotHTTPClient.BodyPolicy
    private let timeout: TimeAmount
    private var timeoutTask: Scheduled<Void>?
    private var channel: (any Channel)?
    private var responseHead: HTTPResponseHead?
    private var responseBody = Data()
    private var finished = false

    init(
        head: HTTPRequestHead,
        body: Data?,
        policy: OneShotHTTPClient.BodyPolicy,
        timeout: TimeAmount,
        promise: EventLoopPromise<OneShotHTTPClient.Response>
    ) {
        self.head = head
        self.requestBody = body
        self.policy = policy
        self.timeout = timeout
        self.promise = promise
    }

    func handlerAdded(context: ChannelHandlerContext) {
        channel = context.channel
        guard context.channel.isActive else { return finish(.failure(.connectionClosed)) }
        timeoutTask = context.eventLoop.scheduleTask(in: timeout) { [weak self] in
            self?.finish(.failure(.timedOut))
        }
        // A failed write also closes the channel or raises an error, which ends the exchange.
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        if let requestBody {
            var buffer = context.channel.allocator.buffer(capacity: requestBody.count)
            buffer.writeBytes(requestBody)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            responseHead = head
        case .body(var buffer):
            guard case .keep(let maxBytes) = policy else { return }
            guard responseBody.count + buffer.readableBytes <= maxBytes else {
                return finish(.failure(.responseTooLarge))
            }
            responseBody.append(contentsOf: buffer.readBytes(length: buffer.readableBytes) ?? [])
        case .end:
            finishWithResponse()
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        finish(.failure(.transport(error.localizedDescription)))
    }

    func channelInactive(context: ChannelHandlerContext) {
        if policy == .discard {
            finishWithResponse()
        } else {
            finish(.failure(.connectionClosed))
        }
    }

    private func finishWithResponse() {
        guard let responseHead else { return finish(.failure(.connectionClosed)) }
        finish(.success(.init(
            status: Int(responseHead.status.code),
            location: responseHead.headers.first(name: "Location"),
            body: responseBody
        )))
    }

    /// Complete the exchange once, and close the connection.
    func finish(_ result: Result<OneShotHTTPClient.Response, OneShotHTTPClient.Failure>) {
        guard !finished else { return }
        finished = true
        timeoutTask?.cancel()
        promise.completeWith(result.mapError { $0 as any Error })
        channel?.close(promise: nil)
        channel = nil
    }
}
#endif
