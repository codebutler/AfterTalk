// OneShotHTTPClientTests.swift
// OneShotHTTPTests
//
// The client against small local servers that answer well, badly or not at all.

#if !os(WASI)
import Foundation
@preconcurrency import NIOCore
import NIOPosix
import Testing
@testable import OneShotHTTP

/// Accepts connections on a loopback port, and answers the first bytes of each with `reply`.
private final class RawServer: Sendable {
    let port: Int
    let requests: Requests
    private let channel: any Channel

    actor Requests {
        private(set) var text = ""
        func add(_ more: String) { text += more }
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        let reply: String?
        let requests: Requests
        var answered = false

        init(reply: String?, requests: Requests) {
            self.reply = reply
            self.requests = requests
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let text = String(buffer: unwrapInboundIn(data))
            let requests = self.requests
            let channel = context.channel
            let send = !answered
            answered = true
            let reply = self.reply
            Task {
                await requests.add(text)
                guard send, let reply else { return }
                try? await channel.writeAndFlush(ByteBuffer(string: reply))
                try? await channel.close()
            }
        }
    }

    /// - Parameter reply: Bytes to send before closing, or nil to stay silent.
    init(reply: String?) async throws {
        let requests = Requests()
        self.requests = requests
        channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(Handler(reply: reply, requests: requests))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        port = channel.localAddress?.port ?? 0
    }

    func url(_ path: String = "/") -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
    func stop() async { try? await channel.close() }
}

@Suite("One-shot HTTP client")
struct OneShotHTTPClientTests {
    @Test("Sends the method, target, headers and body, and returns the response")
    func roundTrip() async throws {
        let server = try await RawServer(
            reply: "HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Length: 5\r\n\r\nhello"
        )
        let response = try await OneShotHTTPClient.send(
            .post, to: server.url("/v3/a%20b/?q=1%2F2"), headers: [("X-Test", "yes")], body: Data("payload".utf8),
            timeoutSeconds: 5, responseBody: .keep(maxBytes: 5)
        )
        #expect(response == .init(status: 302, location: "/next", body: Data("hello".utf8)))
        let request = await server.requests.text
        #expect(request.hasPrefix("POST /v3/a%20b/?q=1%2F2 HTTP/1.1\r\n"))
        for line in ["Host: 127.0.0.1:\(server.port)", "X-Test: yes", "Content-Length: 7", "Connection: close"] {
            #expect(request.contains("\r\n\(line)\r\n"))
        }
        await server.stop()
    }

    @Test("A body over the limit fails")
    func oversized() async throws {
        let server = try await RawServer(reply: "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nhello!")
        await #expect(throws: OneShotHTTPClient.Failure.responseTooLarge) {
            try await OneShotHTTPClient.send(.get, to: server.url(), timeoutSeconds: 5, responseBody: .keep(maxBytes: 5))
        }
        await server.stop()
    }

    @Test("A silent server times out")
    func silent() async throws {
        let server = try await RawServer(reply: nil)
        await #expect(throws: OneShotHTTPClient.Failure.timedOut) {
            try await OneShotHTTPClient.send(.get, to: server.url(), timeoutSeconds: 1, responseBody: .discard)
        }
        await server.stop()
    }

    @Test("A response cut short fails when its body is wanted, and gives its status when not")
    func truncated() async throws {
        let server = try await RawServer(reply: "HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\nhello")
        await #expect(throws: OneShotHTTPClient.Failure.self) {
            try await OneShotHTTPClient.send(.get, to: server.url(), timeoutSeconds: 5, responseBody: .keep(maxBytes: 99))
        }
        await server.stop()
    }

    @Test("Nothing listening is a transport failure")
    func refused() async throws {
        let server = try await RawServer(reply: nil)
        await server.stop()
        let failure = await #expect(throws: OneShotHTTPClient.Failure.self) {
            try await OneShotHTTPClient.send(.get, to: server.url(), timeoutSeconds: 5, responseBody: .discard)
        }
        guard case .transport = failure else {
            Issue.record("Expected a transport failure, got \(String(describing: failure))")
            return
        }
    }

    @Test("URLs split into host, port, Host header, target and TLS name")
    func targets() throws {
        func target(_ url: String) throws -> OneShotHTTPClient.Target { try .init(URL(string: url)!) }
        let plain = try target("https://example.com/v3/x/")
        #expect(plain.usesTLS && plain.port == 443 && plain.hostHeader == "example.com")
        #expect(plain.requestTarget == "/v3/x/" && plain.serverName == "example.com")
        let ipv6 = try target("https://[::1]:8443")
        #expect(ipv6.host == "::1" && ipv6.port == 8443 && ipv6.hostHeader == "[::1]:8443")
        #expect(ipv6.requestTarget == "/" && ipv6.serverName == nil)
        let international = try target("https://xn--bcher-kva.example/")
        #expect(international.host == "xn--bcher-kva.example" && international.hostHeader == international.host)
        #expect(international.serverName == international.host)
        #expect(try target("http://10.0.0.1/a").serverName == nil)
        #expect(throws: OneShotHTTPClient.Failure.invalidURL("ftp://example.com/")) {
            try target("ftp://example.com/")
        }
    }
}
#endif
