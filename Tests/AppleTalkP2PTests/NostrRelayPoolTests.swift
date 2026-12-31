// NostrRelayPoolTests.swift
// `NostrRelayPool` against a WebSocket relay on loopback.

#if !os(WASI)

import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import Testing
@testable import AppleTalkP2P

@Suite("Nostr relay connections")
struct NostrRelayPoolTests {
    /// A relay that says nothing on its own, and answers pings only if told to.
    private final class QuietRelay: ChannelInboundHandler {
        typealias InboundIn = WebSocketFrame
        typealias OutboundOut = WebSocketFrame
        private let answersPings: Bool

        init(answersPings: Bool) { self.answersPings = answersPings }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            guard frame.opcode == .ping, answersPings else { return }
            let pong = WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        }

        static func start(answersPings: Bool) async throws -> any Channel {
            try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .childChannelInitializer { channel in
                    let upgrader = NIOWebSocketServerUpgrader(
                        shouldUpgrade: { channel, _ in channel.eventLoop.makeSucceededFuture(HTTPHeaders()) },
                        upgradePipelineHandler: { channel, _ in
                            channel.eventLoop.makeCompletedFuture {
                                try channel.pipeline.syncOperations.addHandler(QuietRelay(answersPings: answersPings))
                            }
                        }
                    )
                    return channel.pipeline.configureHTTPServerPipeline(
                        withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
                    )
                }
                .bind(host: "127.0.0.1", port: 0).get()
        }
    }

    @Test("A relay that stops answering is dropped, a quiet one that answers pings is kept", arguments: [true, false])
    func liveness(answersPings: Bool) async throws {
        let relay = try await QuietRelay.start(answersPings: answersPings)
        let port = try #require(relay.localAddress?.port)
        let pool = NostrRelayPool(relayURLs: ["ws://127.0.0.1:\(port)/"], pingInterval: .milliseconds(300))
        await pool.start()
        #expect(await pool.connectedRelayCount() == 1)
        var isUp = true
        let deadline = ContinuousClock.now + .seconds(answersPings ? 3 : 10)
        while isUp, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            isUp = await pool.connectedRelayCount() == 1
        }
        #expect(isUp == answersPings)
        await pool.stop()
        try await relay.close().get()
    }
}

#endif // !os(WASI)
