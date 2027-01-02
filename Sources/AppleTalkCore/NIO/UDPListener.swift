// UDPListener.swift
// AppleTalkCore

#if !os(WASI)
import Foundation
public import NIOCore
public import NIOPosix
import Logging
import Utilities

private let udpListenerLogger = Logger(label: "com.codebutler.aftertalk.udp")

/// The UDP socket of a server, which opens again when SwiftNIO closes it.
///
/// SwiftNIO closes a UDP socket as soon as the system refuses to send one packet, for example while the network is
/// away or a firewall blocks the receiver. A server would then look as if it runs, and answer nobody anymore.
public final class UDPListener: Sendable {
    private struct State {
        var current: any Channel
        var openedAt = ContinuousClock.now
        var isClosed = false
    }
    private let state: Locked<State>
    private let bind: @Sendable (Int) -> EventLoopFuture<any Channel>
    /// The port that the system chose, or the one that was asked for. It stays the same when the socket opens again.
    public let port: UInt16

    private init(_ channel: any Channel, port: UInt16, bind: @escaping @Sendable (Int) -> EventLoopFuture<any Channel>) {
        state = Locked(State(current: channel))
        self.port = port
        self.bind = bind
    }

    /// - Parameters:
    ///   - configure: Sets socket options.
    ///   - handler: Gets the packets. Called again for each new socket.
    public static func open(
        on group: any EventLoopGroup,
        host: String,
        port: UInt16,
        configure: @escaping @Sendable (DatagramBootstrap) -> DatagramBootstrap = { $0 },
        handler: @escaping @Sendable () -> any ChannelHandler & Sendable
    ) async throws -> UDPListener {
        let bind: @Sendable (Int) -> EventLoopFuture<any Channel> = { port in
            configure(DatagramBootstrap(group: group))
                .channelInitializer { $0.pipeline.addHandlers([UnanswerableSenderFilter(), handler()]) }
                .bind(host: host, port: port)
        }
        let channel = try await bind(Int(port)).get()
        let listener = UDPListener(channel, port: UInt16(channel.localAddress?.port ?? Int(port)), bind: bind)
        listener.reopen(after: channel)
        return listener
    }

    /// The socket for sending. Ask for it each time, because it changes.
    public var channel: any Channel { state.withLock { $0.current } }

    public func close() async {
        let channel = state.withLock { state in
            state.isClosed = true
            return state.current
        }
        try? await channel.close().get()
    }

    private func reopen(after channel: any Channel) {
        channel.closeFuture.whenComplete { [weak self] _ in
            guard let self, !self.state.withLock({ $0.isClosed }) else { return }
            udpListenerLogger.debug("UDP port \(self.port) was closed after an error and opens again")
            // A socket that fails at once would otherwise keep the processor busy.
            let isNew = self.state.withLock { ContinuousClock.now - $0.openedAt < .seconds(1) }
            self.rebind(on: channel.eventLoop, after: isNew ? .milliseconds(100) : .zero)
        }
    }

    private func rebind(on loop: any EventLoop, after delay: TimeAmount) {
        // Fails only when the server has stopped and its event loop with it.
        loop.scheduleTask(in: delay) { [weak self] in
            guard let self, !self.state.withLock({ $0.isClosed }) else { return }
            self.bind(Int(self.port)).whenComplete { result in
                switch result {
                case .success(let channel):
                    let isWanted = self.state.withLock { state in
                        guard !state.isClosed else { return false }
                        state.current = channel
                        state.openedAt = .now
                        return true
                    }
                    guard isWanted else { return channel.close(promise: nil) }
                    self.reopen(after: channel)
                case .failure(let error):
                    udpListenerLogger.warning("UDP port \(self.port) can't be opened again yet: \(error)")
                    self.rebind(on: loop, after: min(.seconds(30), max(.seconds(1), delay * 2)))
                }
            }
        }
    }
}

/// Drops packets from port 0. No program can have that port, and the system refuses to send an answer there,
/// so that one such packet would close the socket.
public final class UnanswerableSenderFilter: ChannelInboundHandler, Sendable {
    public typealias InboundIn = AddressedEnvelope<ByteBuffer>

    public init() {}

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard unwrapInboundIn(data).remoteAddress.port != 0 else { return }
        context.fireChannelRead(data)
    }
}
#endif
