// NostrRelayPoolTests.swift
// `NostrRelayPool` against a WebSocket relay on loopback.

#if !os(WASI)

import Foundation
import NIOConcurrencyHelpers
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

    /// Ends each subscription at once, and reports it.
    private final class ClosingRelay: ChannelInboundHandler {
        typealias InboundIn = WebSocketFrame
        typealias OutboundOut = WebSocketFrame
        private let onSubscribe: @Sendable (String) -> Void
        init(onSubscribe: @escaping @Sendable (String) -> Void) { self.onSubscribe = onSubscribe }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let text = String(buffer: unwrapInboundIn(data).unmaskedData)
            guard let request = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any],
                  request.first as? String == "REQ", let id = request[1] as? String else { return }
            onSubscribe(id)
            // Twice: the second must not lead to another subscription.
            for _ in 0..<2 {
                let end = ByteBuffer(string: "\n [\n                     \"CLOSED\", \"\(id)\",\"error: too many subscriptions\"]")
                context.write(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: end)), promise: nil)
            }
            context.flush()
        }
    }

    @Test("A subscription that a relay ends is opened again, with growing pauses")
    func closedSubscription() async throws {
        let (opened, reported) = AsyncStream.makeStream(of: String.self)
        let relay = try await QuietRelay.start { ClosingRelay { reported.yield($0) } }
        let port = try #require(relay.localAddress?.port)
        let pool = NostrRelayPool(relayURLs: ["ws://127.0.0.1:\(port)/"], resubscribePause: .milliseconds(50))
        await pool.start()
        let start = ContinuousClock.now
        await pool.subscribe(topicTag: "a-topic", since: nil)
        var subscriptions = opened.makeAsyncIterator()
        for _ in 0..<4 { #expect(await subscriptions.next() == "aft-a-topic") }
        #expect(ContinuousClock.now - start >= .milliseconds(50 + 100 + 200))
        await pool.stop()
        try await relay.close().get()
    }

    /// Sends a number of text messages as soon as something arrives.
    private final class FloodingRelay: ChannelInboundHandler {
        typealias InboundIn = WebSocketFrame
        typealias OutboundOut = WebSocketFrame
        private var messages: [String]
        init(_ messages: [String]) { self.messages = messages }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard unwrapInboundIn(data).opcode == .text else { return }
            for message in messages {
                let frame = WebSocketFrame(fin: true, opcode: .text, data: ByteBuffer(string: message))
                context.write(wrapOutboundOut(frame), promise: nil)
            }
            messages = []
            context.flush()
        }
    }

    @Test("Messages that wait to be handled stop the reading, and all arrive in the end")
    func backPressure() async throws {
        let (count, size) = (40, 900_000)
        let text = String(repeating: "x", count: size)
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(MessageToByteHandler(WebSocketFrameEncoderBytes()))
                    for _ in 0..<count {
                        channel.write(ByteBuffer(string: text), promise: nil)
                    }
                    channel.flush()
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let started = NIOLockedValueBox(0), finished = NIOLockedValueBox(0), isOpen = NIOLockedValueBox(false)
        let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let decoder = ByteToMessageHandler(WebSocketFrameDecoder(maxFrameSize: NostrWSHandler.maxMessageBytes))
                    try channel.pipeline.syncOperations.addHandlers(decoder, NostrWSHandler(onText: { text in
                        started.withLockedValue { $0 += text.utf8.count == size ? 1 : 0 }
                        while !isOpen.withLockedValue({ $0 }) { try? await Task.sleep(for: .milliseconds(10)) }
                        finished.withLockedValue { $0 += 1 }
                    }, onClose: {}))
                }
            }
            .connect(to: try #require(server.localAddress)).get()
        let full = NostrWSHandler.maxWaitingBytes / size + 1
        let deadline = ContinuousClock.now + .seconds(20)
        while started.withLockedValue({ $0 }) < full, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(300))
        // What had been read from the socket before may still come.
        #expect((full...(full + 2)).contains(started.withLockedValue { $0 }))

        isOpen.withLockedValue { $0 = true }
        while finished.withLockedValue({ $0 }) < count, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(finished.withLockedValue { $0 } == count)
        try await client.close().get()
        try await server.close().get()
    }

    /// Frames each buffer as an unmasked text message of a server (RFC 6455 §5.2).
    private final class WebSocketFrameEncoderBytes: MessageToByteEncoder {
        typealias OutboundIn = ByteBuffer
        func encode(data: ByteBuffer, out: inout ByteBuffer) {
            out.writeBytes([0x81, 127])
            out.writeInteger(UInt64(data.readableBytes))
            out.writeImmutableBuffer(data)
        }
    }

    @Test("Events that nobody has read yet are not lost")
    func unreadEvents() async throws {
        let secret = Data(repeating: 7, count: 32)
        let messages = (0..<100).map { i in
            NostrEventBuilder.makeSignedEventFrame(secretKey32: secret, kind: 20000, topicTag: "topic", content: "\(i)")!
                .frame.replacing("[\"EVENT\",", with: "[\"EVENT\",\"s\",", maxReplacements: 1)
        }
        let relay = try await QuietRelay.start { FloodingRelay(messages) }
        let pool = NostrRelayPool(relayURLs: ["ws://127.0.0.1:\(try #require(relay.localAddress?.port))/"])
        await pool.start()
        await pool.subscribe(topicTag: "topic", since: nil)
        // More than the stream holds have been checked by then.
        for _ in 0..<1000 where await pool.relayStatuses().first?.eventsReceived != 100 {
            try await Task.sleep(for: .milliseconds(20))
        }
        var received: Set<String> = []
        for await event in pool.events {
            received.insert(event.content)
            if received.count == messages.count { break }
        }
        #expect(received.count == messages.count)
        await pool.stop()
        try await relay.close().get()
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
