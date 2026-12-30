// DSIHandler.swift
// AfterTalkHelper
//
// XPC handler for DSI I/O operations.
// Manages a single TCP connection to an AFP server and delivers
// complete DSI frames (16-byte header + payload) to the client.
// All DSI semantics (tickle, attention, request IDs) are handled client-side.

import Foundation
import AFPProtocol
import Shared
import Logging
import NIOCore
import NIOPosix

/// Handles DSI I/O for a single XPC connection
final class DSIHandler: NSObject, AfterTalkDSIProtocol, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.dsi")

    /// Pause NIO autoRead once this many frames are queued awaiting XPC recvFrame()
    private static let maxQueuedFrames = 64
    /// The same for the total size. A frame may have 16 MB, so a count alone allows 1 GB.
    private static let maxQueuedBytes = 8 * 1024 * 1024
    /// Resume NIO autoRead once queued frames drain to or below this watermark
    private static let resumeReadThreshold = 16
    private static let resumeReadBytes = 2 * 1024 * 1024

    private let onConnected: (@Sendable (String) -> Void)?
    private let onDisconnected: (@Sendable () -> Void)?

    /// All mutable connection state, protected exclusively by `lock`
    private var channel: (any Channel)?
    private var receivedFrames: [Data] = []
    private var receivedBytes: Int { receivedFrames.reduce(0) { $0 + $1.count } }
    private var pendingRecv: (@Sendable (Data?, (any Error)?) -> Void)?
    private var isConnected = false
    private var disconnectError: (any Error)?
    private var readPaused = false

    private let lock = NSLock()

    init(
        onConnected: (@Sendable (String) -> Void)? = nil,
        onDisconnected: (@Sendable () -> Void)? = nil
    ) {
        self.onConnected = onConnected
        self.onDisconnected = onDisconnected
        super.init()
    }

    // MARK: - AfterTalkDSIProtocol

    private var generation: UInt64 = 0

    func connect(host: String, port: UInt16, reply: @escaping @Sendable ((any Error)?) -> Void) {
        logger.info("DSI connect: \(host):\(port)")

        let (gen, oldChannel) = lock.withLock { () -> (UInt64, (any Channel)?) in
            self.generation &+= 1
            let prev = self.channel
            self.channel = nil
            self.isConnected = false
            self.disconnectError = nil
            self.readPaused = false
            self.receivedFrames.removeAll()
            return (self.generation, prev)
        }

        Task { [self] in
            if let oldChannel {
                try? await oldChannel.close()
            }
            guard self.lock.withLock({ self.generation == gen }) else {
                reply(DSIHandlerError.disconnected)
                return
            }
            do {
                let group = NIOSingletons.posixEventLoopGroup
                let bootstrap = ClientBootstrap(group: group)
                    .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    .channelOption(ChannelOptions.connectTimeout, value: .seconds(10))
                    .channelInitializer { [weak self] channel in
                        guard let self else {
                            return channel.eventLoop.makeSucceededFuture(())
                        }
                        let handler = DSIFrameHandler(
                            onFrame: { [weak self] data in self?.handleIncomingFrame(data, generation: gen) },
                            onError: { [weak self] err in self?.handleChannelError(err, generation: gen) }
                        )
                        return channel.pipeline.addHandler(handler)
                    }

                let channel = try await bootstrap.connect(host: host, port: Int(port)).get()
                let installed: Bool = self.lock.withLock {
                    // The server may have closed the connection already. `connect` cleared the
                    // error, so one that is set now belongs to this connection.
                    guard self.generation == gen, self.disconnectError == nil else { return false }
                    self.channel = channel
                    self.isConnected = true
                    return true
                }
                guard installed else {
                    try? await channel.close()
                    reply(DSIHandlerError.disconnected)
                    return
                }
                self.onConnected?("\(host):\(port)")
                self.logger.info("DSI connected to \(host):\(port)")
                reply(nil)
            } catch {
                self.logger.error("DSI connect failed: \(error)")
                reply(error)
            }
        }
    }

    func sendFrame(_ frame: Data, reply: @escaping @Sendable ((any Error)?) -> Void) {
        let activeChannel = lock.withLock { () -> (any Channel)? in
            isConnected ? channel : nil
        }
        guard let activeChannel else {
            reply(DSIHandlerError.notConnected)
            return
        }

        var buffer = activeChannel.allocator.buffer(capacity: frame.count)
        buffer.writeBytes(frame)

        activeChannel.writeAndFlush(buffer).whenComplete { result in
            switch result {
            case .success:
                reply(nil)
            case .failure(let error):
                reply(error)
            }
        }
    }

    func recvFrame(reply: @escaping @Sendable (Data?, (any Error)?) -> Void) {
        var frameToDeliver: Data?
        var errorToDeliver: (any Error)?
        var channelToResume: (any Channel)?

        lock.lock()
        if !receivedFrames.isEmpty {
            frameToDeliver = receivedFrames.removeFirst()
            if readPaused && receivedFrames.count <= Self.resumeReadThreshold
                && receivedBytes <= Self.resumeReadBytes {
                readPaused = false
                channelToResume = channel
            }
        } else if let error = disconnectError {
            errorToDeliver = error
        } else if !isConnected {
            errorToDeliver = DSIHandlerError.notConnected
        } else if pendingRecv != nil {
            errorToDeliver = DSIHandlerError.recvAlreadyPending
        } else {
            pendingRecv = reply
        }
        lock.unlock()

        if let ch = channelToResume {
            _ = ch.setOption(ChannelOptions.autoRead, value: true)
        }
        if let frame = frameToDeliver {
            reply(frame, nil)
        } else if let error = errorToDeliver {
            reply(nil, error)
        }
    }

    func disconnect(reply: @escaping @Sendable ((any Error)?) -> Void) {
        logger.info("DSI disconnect")

        let (channelToClose, pending) = self.lock.withLock { () -> ((any Channel)?, (@Sendable (Data?, (any Error)?) -> Void)?) in
            self.generation &+= 1
            let ch = self.channel
            self.channel = nil
            self.isConnected = false
            self.disconnectError = nil
            self.readPaused = false
            self.receivedFrames.removeAll()
            let recv = self.pendingRecv
            self.pendingRecv = nil
            return (ch, recv)
        }

        Task {
            if let channelToClose {
                try? await channelToClose.close()
            }

            self.onDisconnected?()
            pending?(nil, DSIHandlerError.disconnected)
            reply(nil)
        }
    }

    // MARK: - Internal Frame Handling

    /// Called by the NIO channel handler when a complete DSI frame is received
    private func handleIncomingFrame(_ frameData: Data, generation gen: UInt64) {
        var pendingToDeliver: (@Sendable (Data?, (any Error)?) -> Void)?
        var channelToPause: (any Channel)?

        lock.lock()
        guard self.generation == gen else {
            lock.unlock()
            return
        }
        if let pending = pendingRecv {
            pendingRecv = nil
            pendingToDeliver = pending
        } else {
            receivedFrames.append(frameData)
            if !readPaused && (receivedFrames.count >= Self.maxQueuedFrames
                || receivedBytes >= Self.maxQueuedBytes) {
                readPaused = true
                channelToPause = channel
            }
        }
        lock.unlock()

        if let ch = channelToPause {
            _ = ch.setOption(ChannelOptions.autoRead, value: false)
        }
        pendingToDeliver?(frameData, nil)
    }

    /// Called when the channel encounters an error or closes
    private func handleChannelError(_ error: (any Error)?, generation gen: UInt64) {
        let (stillCurrent, pending) = lock.withLock { () -> (Bool, (@Sendable (Data?, (any Error)?) -> Void)?) in
            // An error closes the channel, which reports here a second time.
            guard self.generation == gen, disconnectError == nil else { return (false, nil) }
            isConnected = false
            readPaused = false
            disconnectError = error ?? DSIHandlerError.connectionLost
            let recv = pendingRecv
            pendingRecv = nil
            return (true, recv)
        }

        guard stillCurrent else { return }
        onDisconnected?()
        pending?(nil, error ?? DSIHandlerError.connectionLost)
    }
}

// MARK: - NIO Channel Handler

/// NIO channel handler that uses DSIFramer to extract complete DSI frames
private final class DSIFrameHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private var framer = DSIFramer()
    private let onFrame: @Sendable (Data) -> Void
    private let onError: @Sendable ((any Error)?) -> Void

    init(onFrame: @escaping @Sendable (Data) -> Void, onError: @escaping @Sendable ((any Error)?) -> Void) {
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
                // Reconstruct complete frame (header + payload) for client delivery
                let headerData = DSIPacketBuilder.header(
                    flags: packet.header.flags,
                    command: packet.header.command,
                    requestID: packet.header.requestID,
                    errorOrOffset: packet.header.errorCode,
                    payloadLength: packet.header.totalLength
                )
                var frame = headerData
                frame.append(packet.payload)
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

// MARK: - Errors

enum DSIHandlerError: Error, LocalizedError {
    case notConnected
    case disconnected
    case connectionLost
    case recvAlreadyPending

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "DSI: Not connected"
        case .disconnected:
            return "DSI: Disconnected"
        case .connectionLost:
            return "DSI: Connection lost"
        case .recvAlreadyPending:
            return "DSI: Another recv() is already pending"
        }
    }
}
