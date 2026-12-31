// HybridTLSTests.swift
// AfterTalkDaemonTests
//
// Key agreement of the TLS connections that AfterTalk makes and accepts.

#if !os(WASI)

import HybridCrypto
import NIOCore
import NIOEmbedded
import NIOSSL
import NIOTLS
import Testing
@testable import AfterTalkDaemon

@Suite("TLS key agreement")
struct HybridTLSTests {
    /// Runs a handshake in memory and returns whether both sides completed it.
    private func handshake(client: TLSConfiguration, server: TLSConfiguration) throws -> Bool {
        final class Completion: ChannelInboundHandler {
            typealias InboundIn = ByteBuffer
            var isDone = false
            func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
                if case .handshakeCompleted? = event as? TLSUserEvent { isDone = true }
                context.fireUserInboundEventTriggered(event)
            }
            func errorCaught(context: ChannelHandlerContext, error: any Error) {}
        }
        // With the system's trust roots, NIOSSL on macOS asks the Security framework, which answers on
        // another thread. An EmbeddedChannel only works on its own. The certificate is not the subject here.
        var client = client, server = server
        client.trustRoots = .certificates([])
        server.trustRoots = .certificates([])
        let clientDone = Completion(), serverDone = Completion()
        let clientChannel = EmbeddedChannel(), serverChannel = EmbeddedChannel()
        try clientChannel.pipeline.syncOperations.addHandlers([
            NIOSSLClientHandler(context: NIOSSLContext(configuration: client), serverHostname: "localhost"), clientDone,
        ])
        try serverChannel.pipeline.syncOperations.addHandlers([
            NIOSSLServerHandler(context: NIOSSLContext(configuration: server)), serverDone,
        ])
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: 1)
        serverChannel.connect(to: address, promise: nil)
        clientChannel.connect(to: address, promise: nil)
        for _ in 0..<10 {
            while let bytes = try clientChannel.readOutbound(as: ByteBuffer.self) { _ = try? serverChannel.writeInbound(bytes) }
            while let bytes = try serverChannel.readOutbound(as: ByteBuffer.self) { _ = try? clientChannel.writeInbound(bytes) }
        }
        for channel in [clientChannel, serverChannel] {
            channel.close(promise: nil)
            // Ends the wait for the other side's goodbye.
            channel.embeddedEventLoop.advanceTime(by: .seconds(30))
        }
        return clientDone.isDone && serverDone.isDone
    }

    @Test("Both sides offer the hybrid group, and still work with a peer that lacks it")
    func groups() throws {
        var client = TLSConfiguration.makeHybridClientConfiguration()
        client.certificateVerification = .none
        let server = try SelfSignedTLSIdentity.generate().makeServerTLSConfiguration()
        func limited(_ configuration: TLSConfiguration, to curves: [NIOTLSCurve]) -> TLSConfiguration {
            var copy = configuration
            copy.curves = curves
            return copy
        }
        #expect(client.curves?.first == .x25519_MLKEM768)
        #expect(server.curves?.first == .x25519_MLKEM768)
        #expect(try handshake(client: client, server: server))
        for curve in [NIOTLSCurve.x25519_MLKEM768, .x25519, .secp256r1] {
            #expect(try handshake(client: client, server: limited(server, to: [curve])))
            #expect(try handshake(client: limited(client, to: [curve]), server: server))
        }
        // The check itself notices two sides without a common group.
        #expect(try !handshake(client: limited(client, to: [.x25519]), server: limited(server, to: [.x25519_MLKEM768])))
    }
}

#endif
