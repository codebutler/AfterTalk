import NIOCore
import NIOPosix
import NIOSSL
import Synchronization
import Testing
@testable import RetroProxy

/// Answers each request with a text made from its path.
private final class Answering: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private let answer: @Sendable (String) -> String
    private var request = ""

    init(_ answer: @escaping @Sendable (String) -> String) { self.answer = answer }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        request += String(buffer: unwrapInboundIn(data))
        guard request.contains("\r\n\r\n") else { return }
        let path = String(request.split(separator: " ")[1])
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: answer(path)))).assumeIsolated().whenComplete { _ in
            context.close(promise: nil)
        }
    }
}

/// Takes a little of a long request at a time and answers when it has all.
private final class SlowReader: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private let total: Int
    private var received = 0

    init(total: Int) { self.total = total }

    func channelActive(context: ChannelHandlerContext) { context.read() }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        received += unwrapInboundIn(data).readableBytes
        guard received >= total else { return }
        let answer = ByteBuffer(string: "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ndone")
        context.writeAndFlush(wrapOutboundOut(answer)).assumeIsolated().whenComplete { _ in context.close(promise: nil) }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        context.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(100)) { context.read() }
    }
}

/// Collects everything until the connection ends.
private final class Collecting: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private var text = ""
    private let promise: EventLoopPromise<String>

    init(_ promise: EventLoopPromise<String>) { self.promise = promise }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) { text += String(buffer: unwrapInboundIn(data)) }
    func channelInactive(context: ChannelHandlerContext) { promise.succeed(text) }
    func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }
}

@Suite("Retro Proxy: redirects to HTTPS and long uploads", .timeLimit(.minutes(10)))
struct RedirectAndUploadTests {
    private func send(_ request: ByteBuffer, to port: UInt16) async throws -> String {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let promise = loop.makePromise(of: String.self)
        let channel = try await ClientBootstrap(group: loop)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(Collecting(promise)) }
            }
            .connect(host: "127.0.0.1", port: Int(port)).get()
        channel.writeAndFlush(request, promise: nil)
        return try await promise.futureResult.get()
    }

    @Test("A page that moved to HTTPS on another port works again, and the site's other pages stay where they are")
    func redirectToOtherPort() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let certificate = try LoopbackTestCerts.makeServerSSLContext()
        let secure = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: certificate))
                try channel.pipeline.syncOperations.addHandler(Answering { path in
                    let body = "secure \(path)"
                    return "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
                })
            }
        }.bind(host: "127.0.0.1", port: 0).get()
        let securePort = try #require(secure.localAddress?.port)
        let plain = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(Answering {
                    $0 == "/plain" ? "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 3\r\n\r\nold" : "HTTP/1.1 301 Moved\r\nLocation: https://127.0.0.1:\(securePort)\($0)\r\nContent-Length: 0\r\n\r\n"
                })
            }
        }.bind(host: "127.0.0.1", port: 0).get()
        let proxy = RetroHTTPProxyServer(configuration: RetroHTTPProxyConfiguration(
            bindHost: "127.0.0.1", port: 0, allowInsecureUpstreamTLS: true, allowLocalDestinations: true
        ))
        let port = try await proxy.start()
        let site = "http://127.0.0.1:\(try #require(plain.localAddress?.port))"
        for path in ["/", "/style.css", "/"] {
            let answer = try await send(ByteBuffer(string: "GET \(site)\(path) HTTP/1.0\r\n\r\n"), to: port)
            #expect(answer.contains("secure \(path)"))
        }
        #expect(try await send(ByteBuffer(string: "GET \(site)/plain HTTP/1.0\r\n\r\n"), to: port).hasSuffix("old"))
        await proxy.stop()
        try await plain.close().get()
        try await secure.close().get()
    }

    @Test("An upload may take longer than the time limit while the site keeps reading")
    func slowUpload() async throws {
        let size = 12 << 20
        let origin = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_rcvbuf), value: .init(256 << 10))
            .childChannelOption(.autoRead, value: false)
            .childChannelOption(.maxMessagesPerRead, value: 1)
            .childChannelOption(.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: 256 << 10))
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(SlowReader(total: size)) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let proxy = RetroHTTPProxyServer(configuration: RetroHTTPProxyConfiguration(
            bindHost: "127.0.0.1", port: 0, connectTimeoutSeconds: 1, allowLocalDestinations: true
        ))
        let port = try await proxy.start()
        let address = "http://127.0.0.1:\(try #require(origin.localAddress?.port))/up"
        var request = ByteBuffer(
            string: "POST \(address) HTTP/1.0\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size)\r\n\r\n"
        )
        request.writeRepeatingByte(0x41, count: size)
        #expect(try await send(request, to: port).hasSuffix("done"))
        await proxy.stop()
        try await origin.close().get()
    }
}
