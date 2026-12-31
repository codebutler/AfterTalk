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

    @Test("Changed relay settings take effect, before the start and while running")
    func changedRelays() async throws {
        let relays = [try await QuietRelay.start(answersPings: true), try await QuietRelay.start(answersPings: true)]
        let urls = try relays.map { "ws://127.0.0.1:\(try #require($0.localAddress?.port))/" }
        // Nothing listens on the discard port, so a connection attempt to it shows up as a failure.
        let unused = "ws://127.0.0.1:9/"
        let node = P2PManager(
            identity: try NodeIdentity(), trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(
                displayName: "N", visibility: .unlisted, relays: [unused], autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)
            )
        )
        await node.updateConfig { $0.relays = [urls[0]] }
        #expect(await node.snapshot().relayStatuses == [SignalingRelayStatus(url: urls[0], state: .disconnected)])
        await node.start()
        func connected() async -> [String] {
            await node.snapshot().relayStatuses.filter { $0.state == .connected }.map(\.url)
        }
        #expect(await connected() == [urls[0]])
        await node.updateConfig { $0.relays = [urls[1]] }
        #expect(await connected() == [urls[1]])
        #expect(await node.snapshot().relayStatuses.count == 1)
        #expect(await node.snapshot().connectedRelayCount == 1)
        await node.stop()
        for relay in relays { try await relay.close().get() }
    }
}

#endif // !os(WASI)
