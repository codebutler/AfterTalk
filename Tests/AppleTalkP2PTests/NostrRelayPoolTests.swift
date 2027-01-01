// NostrRelayPoolTests.swift
// `NostrRelayPool` against a WebSocket relay on loopback.

#if !os(WASI)

import Foundation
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
            try await start { QuietRelay(answersPings: answersPings) }
        }

        static func start(_ makeHandler: @escaping @Sendable () -> any ChannelInboundHandler) async throws -> any Channel {
            try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .childChannelInitializer { channel in
                    let upgrader = NIOWebSocketServerUpgrader(
                        shouldUpgrade: { channel, _ in channel.eventLoop.makeSucceededFuture(HTTPHeaders()) },
                        upgradePipelineHandler: { channel, _ in
                            channel.eventLoop.makeCompletedFuture {
                                try channel.pipeline.syncOperations.addHandler(makeHandler())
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

    @Test("New relay settings take effect, before the start and while running")
    func changingRelays() async throws {
        let first = try await QuietRelay.start(answersPings: true)
        let second = try await QuietRelay.start(answersPings: true)
        let firstURL = "ws://127.0.0.1:\(try #require(first.localAddress?.port))/"
        let secondURL = "ws://127.0.0.1:\(try #require(second.localAddress?.port))/"
        // Nothing listens on port 1.
        let manager = P2PManager(
            identity: try NodeIdentity(),
            trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(relays: ["ws://127.0.0.1:1/"]),
            enableSTUN: false
        )

        await manager.updateConfig { $0.relays = [firstURL] }
        await manager.start()
        #expect(await manager.snapshot().relayStatuses.map(\.url) == [firstURL])
        #expect(await manager.snapshot().connectedRelayCount == 1)

        await manager.updateConfig { $0.relays = [secondURL] }
        #expect(await manager.snapshot().relayStatuses.map(\.url) == [secondURL])
        #expect(await manager.snapshot().connectedRelayCount == 1)

        await manager.stop()
        try await first.close().get()
        try await second.close().get()
    }

    @Test("Changing all relays forgets the peers seen on the old ones, keeping one relay does not")
    func directoryAfterRelayChange() async throws {
        let manager = P2PManager(
            identity: try NodeIdentity(), trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(relays: ["ws://127.0.0.1:1/", "ws://127.0.0.1:2/"]), enableSTUN: false
        )
        await manager.addDirectoryCard(DirectoryPeerCard(peerID: "ab", displayName: "P", zoneName: "Z"))
        await manager.updateConfig { $0.relays = ["ws://127.0.0.1:2/", "ws://127.0.0.1:3/"] }
        #expect(await manager.directoryCards.count == 1)
        await manager.updateConfig { $0.relays = ["ws://127.0.0.1:4/"] }
        #expect(await manager.directoryCards.isEmpty)
    }

    @Test("The path and query of a relay's address reach it as they were written")
    func requestTarget() async throws {
        let (targets, reported) = AsyncStream.makeStream(of: String.self)
        let relay = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                let upgrader = NIOWebSocketServerUpgrader(
                    shouldUpgrade: { channel, head in
                        reported.yield(head.uri)
                        return channel.eventLoop.makeSucceededFuture(HTTPHeaders())
                    },
                    upgradePipelineHandler: { channel, _ in channel.eventLoop.makeSucceededVoidFuture() }
                )
                return channel.pipeline.configureHTTPServerPipeline(
                    withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
                )
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(relay.localAddress?.port)
        for target in ["/v1/in%20box?token=a%26b", "/"] {
            let pool = NostrRelayPool(relayURLs: ["ws://127.0.0.1:\(port)\(target)"])
            await pool.start()
            var received = targets.makeAsyncIterator()
            #expect(await received.next() == target)
            await pool.stop()
        }
        try await relay.close().get()
    }

    /// Answers each published event with `OK`, and whether it was taken.
    private final class AnsweringRelay: ChannelInboundHandler {
        typealias InboundIn = WebSocketFrame
        typealias OutboundOut = WebSocketFrame
        private let accepts: Bool
        init(accepts: Bool) { self.accepts = accepts }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let text = String(buffer: unwrapInboundIn(data).unmaskedData)
            guard text.hasPrefix("[\"EVENT\""), let event = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any])?.last,
                  let id = (event as? [String: Any])?["id"] as? String else { return }
            let answer = WebSocketFrame(fin: true, opcode: .text, data: ByteBuffer(string: "[\"OK\",\"\(id)\",\(accepts),\"\"]"))
            context.writeAndFlush(wrapOutboundOut(answer), promise: nil)
        }
    }

    @Test("An event counts as published once one relay has taken it", arguments: [[true], [false], [false, true], [false, false]])
    func confirmation(relays: [Bool]) async throws {
        var servers: [any Channel] = []
        for accepts in relays { servers.append(try await QuietRelay.start { AnsweringRelay(accepts: accepts) }) }
        let pool = NostrRelayPool(relayURLs: servers.compactMap { $0.localAddress?.port }.map { "ws://127.0.0.1:\($0)/" })
        await pool.start()
        #expect(await pool.connectedRelayCount() == relays.count)
        let start = ContinuousClock.now
        #expect(try await pool.publishConfirmed(topicTag: "topic", content: "x") == relays.contains(true))
        #expect(ContinuousClock.now - start < .seconds(4), "A refusal by all is known at once")
        await pool.stop()
        for server in servers { try await server.close().get() }
    }

    /// A relay's port that accepts the connection and then says nothing.
    @Test("The connection to a relay that never finishes the handshake is closed")
    func stalledHandshake() async throws {
        let accepted = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: (any Channel).self)
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                accepted.succeed(channel)
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(server.localAddress?.port)
        let pool = NostrRelayPool(relayURLs: ["ws://127.0.0.1:\(port)/"])
        await pool.start()
        let connection = try await accepted.futureResult.get()
        // Ends only if the pool closes its side.
        try await connection.closeFuture.get()
        #expect(await pool.connectedRelayCount() == 0)
        await pool.stop()
        try await server.close().get()
    }
}

private extension P2PManager {
    func addDirectoryCard(_ card: DirectoryPeerCard) { directoryCards[card.peerID] = card }
}

#endif // !os(WASI)
