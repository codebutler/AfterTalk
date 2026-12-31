// LANHTTPTransferClient.swift
// AfterTalkDaemonTests
//
// HTTP client that tests the daemon's streaming `/api/v1/transfers/{id}` routes.

#if !os(WASI)

import Foundation
import Crypto
@preconcurrency import NIOCore
@preconcurrency import NIOPosix
@preconcurrency import NIOHTTP1
import NIOSSL
import AppleTalkP2P
@testable import AfterTalkDaemon

/// Non-blocking SwiftNIO HTTP/HTTPS client for streaming `PUT` and `GET`
/// `/api/v1/transfers/{id}` transfers with optional SHA-256 TLS pinning.
enum LANHTTPTransferClient {
    /// Streams a local file to `PUT <baseURL>/api/v1/transfers/<id>?path=<remotePath>`.
    static func upload(
        baseURL: String,
        transferID: String = UUID().uuidString,
        localURL: URL,
        remotePath: String,
        clientIdentity: NodeIdentity,
        daemonPeerID: String,
        expectedTLSFingerprint: String? = nil
    ) async throws -> LANHTTPTransferReceipt {
        let data = try Data(contentsOf: localURL)
        let sha = Data(SHA256.hash(data: data)).map { String(format: "%02x", $0) }.joined()
        let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? remotePath
        let uri = "/api/v1/transfers/\(transferID)?path=\(encodedPath)"
        var extraHeaders = try LANHTTPAuth.makeHeaders(
            method: "PUT", uri: uri, clientIdentity: clientIdentity, daemonPeerID: daemonPeerID, bodySHA256Hex: sha
        )
        extraHeaders.append(("Content-Type", "application/octet-stream"))

        let (status, _, body) = try await performHTTPRequest(
            baseURL: baseURL,
            method: .PUT,
            uri: uri,
            headers: extraHeaders,
            body: data,
            expectedTLSFingerprint: expectedTLSFingerprint
        )
        guard status == .ok else {
            let msg = String(data: body, encoding: .utf8) ?? "HTTP \(status.code)"
            throw DaemonError.operationFailed("LAN HTTP upload failed (\(status.code)): \(msg)")
        }
        return try JSONDecoder().decode(LANHTTPTransferReceipt.self, from: body)
    }

    /// Streams `GET <baseURL>/api/v1/transfers/<id>?path=<remotePath>` to a local file
    /// and verifies `X-AfterTalk-SHA256`.
    static func download(
        baseURL: String,
        transferID: String = UUID().uuidString,
        remotePath: String,
        localURL: URL,
        clientIdentity: NodeIdentity,
        daemonPeerID: String,
        expectedTLSFingerprint: String? = nil
    ) async throws -> LANHTTPTransferReceipt {
        let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? remotePath
        let uri = "/api/v1/transfers/\(transferID)?path=\(encodedPath)"
        let extraHeaders = try LANHTTPAuth.makeHeaders(
            method: "GET", uri: uri, clientIdentity: clientIdentity, daemonPeerID: daemonPeerID
        )

        let (status, respHeaders, body) = try await performHTTPRequest(
            baseURL: baseURL,
            method: .GET,
            uri: uri,
            headers: extraHeaders,
            body: Data(),
            expectedTLSFingerprint: expectedTLSFingerprint
        )
        guard status == .ok else {
            let msg = String(data: body, encoding: .utf8) ?? "HTTP \(status.code)"
            throw DaemonError.operationFailed("LAN HTTP download failed (\(status.code)): \(msg)")
        }
        let actualSHA = Data(SHA256.hash(data: body)).map { String(format: "%02x", $0) }.joined()
        if let expected = respHeaders.first(name: "X-AfterTalk-SHA256")?.lowercased(),
           !expected.isEmpty, expected != actualSHA {
            throw DaemonError.operationFailed("LAN HTTP download SHA-256 mismatch (expected \(expected), got \(actualSHA)).")
        }
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try body.write(to: localURL, options: .atomic)
        return LANHTTPTransferReceipt(
            transferID: transferID,
            path: localURL.path,
            byteCount: UInt64(body.count),
            sha256Hex: actualSHA
        )
    }

    private static func performHTTPRequest(
        baseURL: String,
        method: HTTPMethod,
        uri: String,
        headers: [(String, String)],
        body: Data,
        expectedTLSFingerprint: String?
    ) async throws -> (HTTPResponseStatus, HTTPHeaders, Data) {
        guard let url = URL(string: baseURL),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host else {
            throw DaemonError.invalidArgument("Invalid HTTP base URL '\(baseURL)'.")
        }
        let useTLS = (scheme == "https")
        let port = url.port ?? (useTLS ? 443 : 80)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let sslContext = try makePinnedClientSSLContext(useTLS: useTLS, expectedFingerprint: expectedTLSFingerprint)
        let expectedNorm = expectedTLSFingerprint.map(SelfSignedTLSIdentity.normalizeFingerprint)
        let sniHost = isIPLiteral(host) ? nil : host

        let respPromise = group.next().makePromise(of: (HTTPResponseStatus, HTTPHeaders, Data).self)
        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(10))
            .channelInitializer { channel in
                do {
                    if let sslContext {
                        let sslHandler = try makeClientSSLHandler(
                            context: sslContext,
                            sniHost: sniHost,
                            expectedNormalizedFingerprint: expectedNorm
                        )
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    try channel.pipeline.syncOperations.addHandler(SimpleHTTPResponseCollector(promise: respPromise))
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }

        do {
            let ch = try await bootstrap.connect(host: host, port: port).get()
            var httpHeaders = HTTPHeaders()
            httpHeaders.add(name: "Host", value: "\(host):\(port)")
            httpHeaders.add(name: "Content-Length", value: String(body.count))
            httpHeaders.add(name: "Connection", value: "close")
            for (k, v) in headers { httpHeaders.add(name: k, value: v) }

            let reqHead = HTTPRequestHead(version: .http1_1, method: method, uri: uri, headers: httpHeaders)
            let result: (HTTPResponseStatus, HTTPHeaders, Data)
            do {
                try await ch.writeAndFlush(HTTPClientRequestPart.head(reqHead)).get()
                if !body.isEmpty {
                    var offset = 0
                    while offset < body.count {
                        let end = min(body.count, offset + 65_536)
                        var buf = ch.allocator.buffer(capacity: end - offset)
                        buf.writeBytes(body[offset..<end])
                        try await ch.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(buf))).get()
                        offset = end
                    }
                }
                try await ch.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
                result = try await respPromise.futureResult.get()
            } catch let requestError {
                // RFC 9112 §6.3: the request is complete once `Content-Length` bytes arrive, so with
                // `Connection: close` (§9.6) the server may answer and close before our zero-byte
                // `.end` write runs, failing it with `ChannelError.ioOnClosedChannel`. The response
                // decides the outcome if one arrived. Closing first (a no-op when already closed)
                // guarantees `channelInactive` settles `respPromise`, so this cannot hang.
                try? await ch.close().get()
                guard let received = try? await respPromise.futureResult.get() else { throw requestError }
                result = received
            }
            try? await ch.close().get()
            try? await group.shutdownGracefully()
            return result
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

private final class SimpleHTTPResponseCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let promise: EventLoopPromise<(HTTPResponseStatus, HTTPHeaders, Data)>
    private var status: HTTPResponseStatus = .internalServerError
    private var headers = HTTPHeaders()
    private var body = Data()

    init(promise: EventLoopPromise<(HTTPResponseStatus, HTTPHeaders, Data)>) {
        self.promise = promise
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            status = head.status
            headers = head.headers
        case .body(var buf):
            if let bytes = buf.readBytes(length: buf.readableBytes) {
                body.append(contentsOf: bytes)
            }
        case .end:
            promise.succeed((status, headers, body))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        promise.fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        promise.fail(ChannelError.eof)
    }
}

#endif
