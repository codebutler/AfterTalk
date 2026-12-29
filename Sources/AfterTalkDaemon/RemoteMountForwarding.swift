// RemoteMountForwarding.swift
// AfterTalkDaemon
//
// Phase 4: Local AFP-over-TCP (DSI) loopback mount forwarding proxy for native
// macOS Finder FSKit and Linux FUSE 3 mounts over a remote daemon's encrypted
// Plane 2 binary tunnel.
//
// Architecture:
// - Binds a local non-blocking SwiftNIO TCP listener on `127.0.0.1:<port>`.
// - For each accepted Finder / FSKit / FUSE 3 / `aft afp mount` connection,
//   opens a raw DSI Plane 2 `.afp` channel (`mode: "raw_dsi"`) on the remote
//   daemon's `BinaryTunnelMultiplexer`, transparently piping DSI frames to the
//   remote daemon's target AFP server (`remoteHost:remotePort`).
// - Never blocks Swift's cooperative thread pool (100% SwiftNIO EventLoop I/O).

#if !os(WASI)

import Foundation
import NIOCore
import NIOPosix

/// Local TCP loopback proxy exposing a remote daemon's AFP-over-TCP server on
/// `127.0.0.1:<localPort>` so macOS Finder FSKit (`afp://127.0.0.1:<port>/<Vol>`)
/// and Linux FUSE 3 (`aft afp mount`) can mount remote vintage Mac or NAS volumes
/// transparently through an encrypted P2P or WSS admin session.
public actor RemoteAFPMountForwarder {
    private let mux: BinaryTunnelMultiplexer
    private let remoteHost: String
    private let remotePort: UInt16
    private let bindHost: String
    private let requestedLocalPort: UInt16

    private var group: MultiThreadedEventLoopGroup?
    private var serverChannel: (any Channel)?
    private var boundLocalPort: UInt16?

    public init(
        mux: BinaryTunnelMultiplexer,
        remoteHost: String = "127.0.0.1",
        remotePort: UInt16 = 548,
        bindHost: String = "127.0.0.1",
        localPort: UInt16 = 0
    ) {
        self.mux = mux
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.bindHost = bindHost
        self.requestedLocalPort = localPort
    }

    /// Starts the local loopback TCP forwarder and returns the bound local port.
    public func start() async throws -> UInt16 {
        if let port = boundLocalPort { return port }
        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let capturedMux = mux
        let targetHost = remoteHost
        let targetPort = remotePort

        let ch = try await ServerBootstrap(group: elg)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { child in
                let (rxStream, rxCont) = AsyncStream.makeStream(of: Data.self)
                let handler = LoopbackMountInboundHandler(continuation: rxCont)
                return child.pipeline.addHandler(handler).map {
                    Task {
                        await Self.bridgeAcceptedClient(
                            tcpChannel: child,
                            inboundBytes: rxStream,
                            mux: capturedMux,
                            remoteHost: targetHost,
                            remotePort: targetPort
                        )
                    }
                }
            }
            .bind(host: bindHost, port: Int(requestedLocalPort))
            .get()

        let actualPort = UInt16(ch.localAddress?.port ?? Int(requestedLocalPort))
        self.group = elg
        self.serverChannel = ch
        self.boundLocalPort = actualPort
        return actualPort
    }

    /// Returns a standard `afp://` URL ready for macOS Finder / FSKit or Linux FUSE 3 mounting.
    public func localMountURL(volume: String? = nil) -> String? {
        guard let port = boundLocalPort else { return nil }
        if let volume, !volume.isEmpty {
            let encoded = volume.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? volume
            return "afp://\(bindHost):\(port)/\(encoded)"
        }
        return "afp://\(bindHost):\(port)"
    }

    /// Stops the local loopback forwarder and releases its SwiftNIO event loop group.
    public func stop() async {
        boundLocalPort = nil
        if let ch = serverChannel {
            serverChannel = nil
            try? await ch.close().get()
        }
        if let elg = group {
            group = nil
            try? await elg.shutdownGracefully()
        }
    }

    private static func bridgeAcceptedClient(
        tcpChannel: any Channel,
        inboundBytes: AsyncStream<Data>,
        mux: BinaryTunnelMultiplexer,
        remoteHost: String,
        remotePort: UInt16
    ) async {
        do {
            let (tunnelChannel, _) = try await mux.openChannel(
                kind: .afp,
                params: [
                    "mode": .string("raw_dsi"),
                    "host": .string(remoteHost),
                    "port": .int(Int(remotePort)),
                ]
            )

            let remoteToLocal = Task {
                for await bytes in tunnelChannel.incoming {
                    var buf = tcpChannel.allocator.buffer(capacity: bytes.count)
                    buf.writeBytes(bytes)
                    do {
                        try await tcpChannel.writeAndFlush(buf).get()
                    } catch {
                        break
                    }
                }
                try? await tcpChannel.close().get()
            }

            for await outBytes in inboundBytes {
                do {
                    try await tunnelChannel.send(outBytes)
                } catch {
                    break
                }
            }

            try? await tunnelChannel.sendEOF()
            remoteToLocal.cancel()
            await tunnelChannel.close()
        } catch {
            try? await tcpChannel.close().get()
        }
    }
}

private final class LoopbackMountInboundHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let continuation: AsyncStream<Data>.Continuation

    init(continuation: AsyncStream<Data>.Continuation) {
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        if let bytes = buf.readBytes(length: buf.readableBytes), !bytes.isEmpty {
            continuation.yield(Data(bytes))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        continuation.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        continuation.finish()
        context.close(promise: nil)
    }
}

#endif
