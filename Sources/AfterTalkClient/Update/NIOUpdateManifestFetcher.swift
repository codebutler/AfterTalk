// NIOUpdateManifestFetcher.swift
// AfterTalkClient
//
// SwiftNIO + NIOSSL HTTPS GET client for `latest.json` on Linux (and compiled on
// macOS so loopback tests exercise the exact Linux wire path). Avoids
// FoundationNetworking/libcurl so `--static-swift-stdlib` release binaries have
// zero extra runtime dependencies.
//
// GitHub serves `releases/latest/download/latest.json` as a chain of `302 Found`
// redirects (github.com → release asset → objects.githubusercontent.com), so this
// client follows up to 5 redirects per RFC 9110 §15.4 (resolving relative
// `Location` values against the request URI per RFC 9110 §10.2.2 / RFC 3986 §5).

#if !os(WASI)
public import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Cross-platform HTTP(S) `GET` fetcher with redirect following and a 1 MiB body cap.
public struct NIOUpdateManifestFetcher: UpdateManifestFetching {
    /// Maximum redirects followed before failing (browsers typically allow ~20; GitHub needs 2).
    public static let maxRedirects = 5

    public init() {}

    public func fetch(_ url: URL, timeoutSeconds: Int) async throws -> Data {
        var current = url
        for _ in 0...Self.maxRedirects {
            let response = try await Self.performGET(current, timeoutSeconds: timeoutSeconds)
            switch response.status {
            case 200...299:
                return response.body
            case 301, 302, 303, 307, 308:
                // RFC 9110 §15.4: follow the Location target (relative references allowed).
                guard let location = response.location,
                      let next = URL(string: location, relativeTo: current)?.absoluteURL else {
                    throw UpdateFetchError.httpStatus(response.status)
                }
                // The manifest says what to download, so it must not start to travel unprotected.
                guard next.scheme?.lowercased() == "https" || current.scheme?.lowercased() != "https" else {
                    throw UpdateFetchError.unsupportedURL(next.absoluteString)
                }
                current = next
            default:
                throw UpdateFetchError.httpStatus(response.status)
            }
        }
        throw UpdateFetchError.tooManyRedirects
    }

    struct RawResponse: Sendable {
        var status: Int
        var location: String?
        var body: Data
    }

    static func performGET(_ url: URL, timeoutSeconds: Int) async throws -> RawResponse {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else {
            throw UpdateFetchError.unsupportedURL(url.absoluteString)
        }
        let isHTTPS = scheme == "https"
        let port = url.port ?? (isHTTPS ? 443 : 80)

        // RFC 9112 §3.2.1 origin-form request target: absolute-path [ "?" query ].
        let requestURI: String = {
            var uri = url.path.isEmpty ? "/" : url.path
            if let query = url.query, !query.isEmpty {
                uri += "?\(query)"
            }
            return uri
        }()
        // RFC 9110 §7.2: Host carries the port only when it differs from the scheme default.
        let hostHeader: String
        if let explicitPort = url.port, explicitPort != (isHTTPS ? 443 : 80) {
            hostHeader = "\(host):\(explicitPort)"
        } else {
            hostHeader = host
        }

        let sslContext: NIOSSLContext? = isHTTPS
            ? try NIOSSLContext(configuration: TLSConfiguration.makeClientConfiguration())
            : nil
        // RFC 6066 §3: literal IPv4/IPv6 addresses are not permitted in TLS SNI.
        let sniHost: String? = isIPLiteral(host) ? nil : host

        let group = MultiThreadedEventLoopGroup.singleton
        let promise = OnceCompletingPromise(group.next().makePromise(of: RawResponse.self))
        let timeout = TimeAmount.seconds(Int64(max(1, timeoutSeconds)))

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(timeout)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let sslContext {
                        let tls = try NIOSSLClientHandler(context: sslContext, serverHostname: sniHost)
                        try channel.pipeline.syncOperations.addHandler(tls)
                    }
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    try channel.pipeline.syncOperations.addHandler(
                        UpdateHTTPGetHandler(uri: requestURI, hostHeader: hostHeader, promise: promise)
                    )
                }
            }

        let channel: any Channel
        do {
            channel = try await bootstrap.connect(host: host, port: port).get()
        } catch {
            promise.complete(.failure(error))
            throw UpdateFetchError.offline(error.localizedDescription)
        }
        let timeoutTask = channel.eventLoop.scheduleTask(in: timeout) {
            promise.complete(.failure(UpdateFetchError.offline("Request timed out")))
            channel.close(promise: nil)
        }
        defer { timeoutTask.cancel() }
        do {
            let response = try await promise.futureResult.get()
            try? await channel.close().get()
            return response
        } catch let error as UpdateFetchError {
            try? await channel.close().get()
            throw error
        } catch {
            try? await channel.close().get()
            throw UpdateFetchError.offline(error.localizedDescription)
        }
    }

    /// `true` for IPv4/IPv6 literals (excluded from TLS SNI per RFC 6066 §3).
    static func isIPLiteral(_ host: String) -> Bool {
        var v4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 { return true }
        var v6 = in6_addr()
        let stripped = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return stripped.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1
    }
}

/// Wraps an `EventLoopPromise` so racing completions (response, timeout, connect failure,
/// channel close) complete it exactly once — NIO treats double completion as a programmer error
/// and leaked (never-completed) promises trip debug assertions.
final class OnceCompletingPromise<Value: Sendable>: @unchecked Sendable {
    private let promise: EventLoopPromise<Value>
    private let lock = NSLock()
    private var completed = false

    init(_ promise: EventLoopPromise<Value>) {
        self.promise = promise
    }

    var futureResult: EventLoopFuture<Value> { promise.futureResult }

    func complete(_ result: Result<Value, any Error>) {
        lock.lock()
        let shouldComplete = !completed
        completed = true
        lock.unlock()
        if shouldComplete {
            promise.completeWith(result)
        }
    }
}

/// Sends one HTTP/1.1 `GET` and fulfills `promise` with status, `Location`, and body bytes.
private final class UpdateHTTPGetHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let uri: String
    private let hostHeader: String
    private let promise: OnceCompletingPromise<NIOUpdateManifestFetcher.RawResponse>
    private var status: Int?
    private var location: String?
    private var body = Data()

    init(uri: String, hostHeader: String, promise: OnceCompletingPromise<NIOUpdateManifestFetcher.RawResponse>) {
        self.uri = uri
        self.hostHeader = hostHeader
        self.promise = promise
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: hostHeader)
        headers.add(name: "Accept", value: "application/json")
        headers.add(name: "User-Agent", value: "AfterTalk")
        // One request per connection keeps redirects to other hosts trivial (RFC 9112 §9.6).
        headers.add(name: "Connection", value: "close")
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: uri, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            status = Int(head.status.code)
            location = head.headers.first(name: "Location")
        case .body(var buffer):
            guard body.count + buffer.readableBytes <= maxManifestBytes else {
                finish(.failure(UpdateFetchError.responseTooLarge))
                context.close(promise: nil)
                return
            }
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                body.append(contentsOf: bytes)
            }
        case .end:
            if let status {
                finish(.success(.init(status: status, location: location, body: body)))
            } else {
                finish(.failure(UpdateFetchError.offline("Response ended without a status line")))
            }
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        finish(.failure(UpdateFetchError.offline(error.localizedDescription)))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(UpdateFetchError.offline("Connection closed before the response completed")))
    }

    private func finish(_ result: Result<NIOUpdateManifestFetcher.RawResponse, any Error>) {
        promise.complete(result)
    }
}
#endif
