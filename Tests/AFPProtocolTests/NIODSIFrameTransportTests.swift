// NIODSIFrameTransportTests.swift
// AFPProtocolTests
//
// The TCP connection to a file server, against a server on this computer that sends chosen bytes.

@testable import AFPProtocol
import Foundation
import NIOCore
import NIOPosix
import Synchronization
import Testing

@Suite("DSI over TCP: connection", .timeLimit(.minutes(1)))
struct NIODSIFrameTransportTests {
    /// Sends `bytes` to each client, then hangs up if asked to.
    private final class Sender: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        let bytes: Data
        let hangUp: Bool
        init(_ bytes: Data, hangUp: Bool) { self.bytes = bytes; self.hangUp = hangUp }
        func channelActive(context: ChannelHandlerContext) {
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: bytes)), promise: nil)
            if hangUp { context.close(promise: nil) }
        }
    }

    private func withServer(
        sending bytes: Data, hangUp: Bool = false,
        _ body: (NIODSIFrameTransport, _ losses: AsyncStream<Void>, _ lossCount: () -> Int) async throws -> Void
    ) async throws {
        let server = try await ServerBootstrap(group: NIOSingletons.posixEventLoopGroup)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(Sender(bytes, hangUp: hangUp))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let count = Counter()
        let (losses, lost) = AsyncStream.makeStream(of: Void.self)
        let port = try #require(server.localAddress?.port)
        let transport = NIODSIFrameTransport(host: "127.0.0.1", port: UInt16(port)) {
            count.value.withLock { $0 += 1 }
            lost.yield()
        }
        let result: Result<Void, any Error>
        do {
            try await transport.connect()
            result = .success(try await body(transport, losses, { count.value.withLock { $0 } }))
        } catch {
            result = .failure(error)
        }
        await transport.disconnect()
        try? await server.close()
        try result.get()
    }

    private final class Counter: Sendable { let value = Mutex(0) }

    @Test("A lost connection is reported once, even when nobody is reading, and what came before it can still be read")
    func lossIsReported() async throws {
        let tickle = DSIPacketBuilder.ticklePacket(requestID: 7)
        try await withServer(sending: tickle, hangUp: true) { transport, losses, lossCount in
            for await _ in losses { break }
            let frame = try await transport.recv()
            #expect(frame == tickle)
            await #expect(throws: DSIError.connectionClosed) { _ = try await transport.recv() }
            await #expect(throws: DSIError.notConnected) { try await transport.send(tickle) }
            await transport.disconnect()
            #expect(lossCount() == 1)
        }
    }

    @Test("Hanging up ourselves is not a loss")
    func disconnectIsNoLoss() async throws {
        let tickle = DSIPacketBuilder.ticklePacket(requestID: 7)
        try await withServer(sending: tickle) { transport, _, lossCount in
            let frame = try await transport.recv()
            #expect(frame == tickle)
            await transport.disconnect()
            #expect(lossCount() == 0)
        }
    }

    @Test("A frame that is malformed or too large ends the connection", arguments: [
        Data(repeating: 0xFF, count: 16),
        DSIPacketBuilder.requestHeader(command: .command, requestID: 1, writeOffset: 0, payloadLength: UInt32(DSIFramer.maxPayloadSize + 1)),
    ])
    func badFrame(_ bytes: Data) async throws {
        try await withServer(sending: bytes) { transport, _, lossCount in
            await #expect(throws: DSIFramer.FramingError.self) { _ = try await transport.recv() }
            await #expect(throws: DSIError.notConnected) { try await transport.send(bytes) }
            #expect(lossCount() == 1)
        }
    }
}

@Suite("DSI receive backlog")
struct FrameBacklogTests {
    @Test("Reading pauses at the frame or byte limit and goes on once most is taken")
    func limits() {
        let frames = FrameBacklog()
        for _ in 1..<FrameBacklog.maxFrames { #expect(!frames.add(bytes: 16)) }
        #expect(frames.add(bytes: 16))
        #expect(!frames.add(bytes: 16), "reading is paused only once")
        for _ in 0..<(FrameBacklog.maxFrames - FrameBacklog.resumeFrames) { #expect(!frames.remove(bytes: 16)) }
        #expect(frames.remove(bytes: 16))

        let bytes = FrameBacklog()
        #expect(bytes.add(bytes: FrameBacklog.maxBytes))
        #expect(bytes.remove(bytes: FrameBacklog.maxBytes))
    }
}
