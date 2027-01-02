// UDPListenerTests.swift
// AppleTalkCoreTests

import Foundation
import NIOCore
import NIOPosix
import Testing
import TestSupport
@testable import AppleTalkCore

@Suite("UDP servers", .timeLimit(.minutes(3)))
struct UDPListenerTests {
    private final class Echo: ChannelInboundHandler, Sendable {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        func channelRead(context: ChannelHandlerContext, data: NIOAny) { context.writeAndFlush(data, promise: nil) }
    }

    private final class Collector: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        private let lock = NSLock()
        private var count = 0
        var isAnswered: Bool { lock.withLock { count > 0 } }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) { lock.withLock { count += 1 } }
    }

    /// Asks the echo server until it answers.
    private func answers(at port: UInt16) async throws -> Bool {
        let collector = Collector()
        let client = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(collector) }
            .bind(host: "127.0.0.1", port: 0).get()
        let server = try SocketAddress(ipAddress: "127.0.0.1", port: Int(port))
        for _ in 0..<120 where !collector.isAnswered {
            try await client.writeAndFlush(AddressedEnvelope(remoteAddress: server, data: ByteBuffer(string: "hi")))
            try await Task.sleep(for: .milliseconds(250))
        }
        try await client.close()
        return collector.isAnswered
    }

    @Test("A server answers again after a packet that could not be sent")
    func failedSend() async throws {
        let listener = try await UDPListener.open(
            on: MultiThreadedEventLoopGroup.singleton, host: "0.0.0.0", port: 0, handler: { Echo() }
        )
        let port = listener.port
        #expect(try await answers(at: port))
        for _ in 0..<3 {
            let channel = listener.channel
            // Nobody can have port 0, so the system refuses, and SwiftNIO closes the socket. macOS refuses only when
            // the socket is on all addresses, as the sockets of the servers are.
            let nobody = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
            await #expect(throws: (any Error).self) {
                try await channel.writeAndFlush(AddressedEnvelope(remoteAddress: nobody, data: ByteBuffer(string: "x")))
            }
            try await channel.closeFuture.get()
            #expect(try await answers(at: port))
        }
        await listener.close()
    }

    @Test("A stopped server does not open its port again")
    func stopped() async throws {
        let listener = try await UDPListener.open(
            on: MultiThreadedEventLoopGroup.singleton, host: "127.0.0.1", port: 0, handler: { Echo() }
        )
        let channel = listener.channel
        await listener.close()
        try await Task.sleep(for: .milliseconds(300))
        #expect(listener.channel === channel)
        #expect(!channel.isActive)
    }
}
