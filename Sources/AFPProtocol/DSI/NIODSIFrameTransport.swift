#if !os(WASI)
// NIODSIFrameTransport.swift
// AFPProtocol
//
// DSIFrameTransport implementation using SwiftNIO for direct TCP connections.
// Handles TCP connection, DSI frame extraction, and frame queuing.

public import Foundation
import Logging
import Utilities
import NIOCore
import NIOPosix
#if os(macOS)
import os.log
#endif

#if os(macOS)
private let nioLog = OSLog(subsystem: "com.codebutler.aftertalk.dsi", category: "nio-transport")
#endif

/// Carries DSI packets over a TCP connection of its own.
public actor NIODSIFrameTransport: DSIFrameTransport {
    private let logger = Logger(label: "com.codebutler.aftertalk.dsi.nio")

    private let host: String
    private let port: UInt16
    private let unixSocketPath: String?
    private let eventLoopGroup: any EventLoopGroup
    private let onConnectionLost: (@Sendable () -> Void)?

    private var channel: (any Channel)?
    private var isConnected = false

    /// Frames received from NIO handler, waiting for recv() callers
    private var frameQueue: [Data] = []

    /// Continuations waiting for frames from NIO handler
    private var waiters: [CheckedContinuation<Data, any Error>] = []

    /// Received data that no caller has taken yet. Reading from the network pauses above its limit.
    private var backlog = FrameBacklog()

    /// Error from channel closure
    private var channelError: (any Error)?

    /// Monotonic generation incremented on connect/disconnect so stale callbacks
    /// from a closed channel never tear down a freshly reconnected channel.
    private var connectionGeneration: UInt64 = 0

    // MARK: - Initialization

    /// - Parameter onConnectionLost: Called once when an open connection ends, also when nobody waits
    ///   in `recv()`. Not called for `disconnect()`.
    public init(host: String, port: UInt16 = 548, onConnectionLost: (@Sendable () -> Void)? = nil) {
        self.host = host
        self.port = port
        self.unixSocketPath = nil
        self.eventLoopGroup = NIOSingletons.posixEventLoopGroup
        self.onConnectionLost = onConnectionLost
    }

    /// Initialize with a Unix domain socket path
    public init(unixSocketPath: String) {
        self.host = "unix"
        self.port = 0
        self.unixSocketPath = unixSocketPath
        self.eventLoopGroup = NIOSingletons.posixEventLoopGroup
        self.onConnectionLost = nil
    }

    // MARK: - DSIFrameTransport

    private var isConnecting = false

    public func connect() async throws {
        guard !isConnected, !isConnecting else { return }

        isConnecting = true
        connectionGeneration &+= 1
        let gen = connectionGeneration
        defer {
            if connectionGeneration == gen {
                isConnecting = false
            }
        }
        channelError = nil
        frameQueue.removeAll()

        #if os(macOS)
        unsafe os_log(.error, log: nioLog, "NIO DSI: Connecting to %{public}@:%{public}d", self.host, self.port)
        #endif
        logger.info("Connecting to \(self.host):\(self.port)")

        let backlog = FrameBacklog()
        self.backlog = backlog

        // One consumer, so frames and the end of the connection arrive in order.
        let (events, continuation) = AsyncStream.makeStream(of: Result<Data, any Error>.self)
        let handler = NIODSIFrameHandler(backlog: backlog) { frameData in
            continuation.yield(.success(frameData))
        } onError: { error in
            continuation.yield(.failure(error ?? DSIError.connectionClosed))
            continuation.finish()
        }
        Task { [weak self] in
            for await event in events {
                switch event {
                case .success(let frame): await self?.handleFrame(frame, generation: gen)
                case .failure(let error): await self?.handleError(error, generation: gen)
                }
            }
        }

        let bootstrap = ClientBootstrap(group: eventLoopGroup)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelOption(ChannelOptions.connectTimeout, value: .seconds(10))
            .channelInitializer { channel in
                channel.pipeline.addHandler(handler)
            }

        do {
            let newChannel: any Channel
            if let socketPath = unixSocketPath {
                #if os(macOS)
                unsafe os_log(.error, log: nioLog, "NIO DSI: Unix socket: %{public}@", socketPath)
                #endif
                newChannel = try await bootstrap.connect(unixDomainSocketPath: socketPath).get()
            } else {
                newChannel = try await bootstrap.connect(host: host, port: Int(port)).get()
            }
            guard connectionGeneration == gen else {
                try? await newChannel.close()
                throw DSIError.connectionClosed
            }
            channel = newChannel
            // The server may have hung up already. Its last frames can still be read.
            isConnected = channelError == nil
            logger.info("Connected to \(self.host):\(self.port)")
        } catch {
            continuation.finish()
            logger.error("Connection failed: \(error)")
            throw error
        }
    }

    public func send(_ frame: Data) async throws {
        guard let channel = channel, isConnected else {
            throw DSIError.notConnected
        }

        var buffer = channel.allocator.buffer(capacity: frame.count)
        buffer.writeBytes(frame)
        try await channel.writeAndFlush(buffer)
    }

    public func recv() async throws -> Data {
        // If there's a queued frame, return it immediately
        if !frameQueue.isEmpty {
            let frame = frameQueue.removeFirst()
            frameTaken(frame)
            return frame
        }

        // If the channel is closed, throw
        if let error = channelError {
            throw error
        }

        if !isConnected {
            throw DSIError.notConnected
        }

        // Wait for the next frame
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    public func disconnect() async {
        logger.debug("Disconnecting from \(self.host)")

        connectionGeneration &+= 1
        isConnecting = false
        isConnected = false

        // Close channel
        let existingChannel = channel
        channel = nil
        try? await existingChannel?.close()
        channelError = nil
        frameQueue.removeAll()

        // Fail all waiting continuations
        let pendingWaiters = waiters
        waiters.removeAll()
        for waiter in pendingWaiters {
            waiter.resume(throwing: DSIError.connectionClosed)
        }
    }

    // MARK: - Frame Handling

    private func handleFrame(_ frameData: Data, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            waiter.resume(returning: frameData)
            frameTaken(frameData)
        } else {
            frameQueue.append(frameData)
        }
    }

    private func frameTaken(_ frame: Data) {
        if backlog.remove(bytes: frame.count), let channel {
            channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
    }

    private func handleError(_ error: (any Error)?, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        isConnected = false
        channelError = error ?? DSIError.connectionClosed

        let pendingWaiters = waiters
        waiters.removeAll()
        for waiter in pendingWaiters {
            waiter.resume(throwing: error ?? DSIError.connectionClosed)
        }
        onConnectionLost?()
    }
}

// MARK: - Back-Pressure

/// Counts the frames between the network and `recv()`, so that a server that sends faster than the
/// caller reads can't fill memory.
final class FrameBacklog: Sendable {
    static let maxFrames = 64
    static let maxBytes = 8 * 1024 * 1024
    static let resumeFrames = 16
    static let resumeBytes = 2 * 1024 * 1024

    private let waiting = Locked((frames: 0, bytes: 0, isPaused: false))

    /// Counts a received frame. Returns `true` when reading has to pause now.
    func add(bytes count: Int) -> Bool {
        waiting.withLock {
            $0.frames += 1
            $0.bytes += count
            guard !$0.isPaused, $0.frames >= Self.maxFrames || $0.bytes >= Self.maxBytes else { return false }
            $0.isPaused = true
            return true
        }
    }

    /// Counts a frame that a caller took. Returns `true` when reading can go on.
    func remove(bytes count: Int) -> Bool {
        waiting.withLock {
            $0.frames -= 1
            $0.bytes -= count
            guard $0.isPaused, $0.frames <= Self.resumeFrames, $0.bytes <= Self.resumeBytes else { return false }
            $0.isPaused = false
            return true
        }
    }
}

// MARK: - NIO Channel Handler

/// Cuts what arrives on the connection into DSI packets and passes them on.
///
/// Unchecked because SwiftNIO calls a handler only on its connection's event loop, where `framer` is used.
private final class NIODSIFrameHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private var framer = DSIFramer()
    private let backlog: FrameBacklog
    private let onFrame: @Sendable (Data) -> Void
    private let onError: @Sendable ((any Error)?) -> Void

    init(backlog: FrameBacklog, onFrame: @escaping @Sendable (Data) -> Void, onError: @escaping @Sendable ((any Error)?) -> Void) {
        self.backlog = backlog
        self.onFrame = onFrame
        self.onError = onError
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var byteBuffer = unwrapInboundIn(data)
        guard let bytes = byteBuffer.readBytes(length: byteBuffer.readableBytes) else {
            return
        }

        do {
            let packets = try framer.feed(Data(bytes))
            for packet in packets {
                // Reconstruct complete frame (header + payload)
                let headerData = DSIPacketBuilder.header(
                    flags: packet.header.flags,
                    command: packet.header.command,
                    requestID: packet.header.requestID,
                    errorOrOffset: packet.header.errorCode,
                    payloadLength: packet.header.totalLength
                )
                var frame = headerData
                frame.append(packet.payload)
                if backlog.add(bytes: frame.count) {
                    context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
                }
                onFrame(frame)
            }
        } catch {
            // The stream has no frame boundary to continue from.
            onError(error)
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        onError(nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        onError(error)
        context.close(promise: nil)
    }
}
#endif // !os(WASI)
