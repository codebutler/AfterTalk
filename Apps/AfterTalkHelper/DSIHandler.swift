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
    /// Resume NIO autoRead once queued frames drain to or below this watermark
    private static let resumeReadThreshold = 16

    private let onConnected: (@Sendable (String) -> Void)?
    private let onDisconnected: (@Sendable () -> Void)?

    /// All mutable connection state, protected exclusively by `lock`
    private var channel: Channel?
    private var receivedFrames: [Data] = []
    private var pendingRecv: (@Sendable (Data?, Error?) -> Void)?
    private var isConnected = false
    private var disconnectError: Error?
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

    func connect(host: String, port: UInt16, reply: @escaping @Sendable (Error?) -> Void) {
        logger.info("DSI connect: \(host):\(port)")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)

        Task {
            do {
                let group = NIOSingletons.posixEventLoopGroup
                let bootstrap = ClientBootstrap(group: group)
                    .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    .channelOption(ChannelOptions.connectTimeout, value: .seconds(10))
                    .channelInitializer { [weak self] channel in
                        guard let self else {
                            return channel.eventLoop.makeSucceededFuture(())
                        }
                        let handler = DSIFrameHandler(onFrame: self.handleIncomingFrame, onError: self.handleChannelError)
                        return channel.pipeline.addHandler(handler)
                    }

                let channel = try await bootstrap.connect(host: host, port: Int(port)).get()
                let oldChannel = self.lock.withLock { () -> Channel? in
                    let prev = self.channel
                    self.channel = channel
                    self.isConnected = true
                    self.disconnectError = nil
                    self.readPaused = false
                    self.receivedFrames.removeAll()
                    return prev
                }
                if let oldChannel {
                    try? await oldChannel.close()
                }
                self.onConnected?("\(host):\(port)")
                self.logger.info("DSI connected to \(host):\(port)")
                sendableReply(nil)
            } catch {
                self.logger.error("DSI connect failed: \(error)")
                sendableReply(error)
            }
        }
    }

    func sendFrame(_ frame: Data, reply: @escaping @Sendable (Error?) -> Void) {
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)

        let activeChannel = lock.withLock { () -> Channel? in
            isConnected ? channel : nil
        }
        guard let activeChannel else {
            sendableReply(DSIHandlerError.notConnected)
            return
        }

        var buffer = activeChannel.allocator.buffer(capacity: frame.count)
        buffer.writeBytes(frame)

        activeChannel.writeAndFlush(buffer).whenComplete { result in
            switch result {
            case .success:
                sendableReply(nil)
            case .failure(let error):
                sendableReply(error)
            }
        }
    }

    func recvFrame(reply: @escaping @Sendable (Data?, Error?) -> Void) {
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Data?, Error?) -> Void).self)

        var frameToDeliver: Data?
        var errorToDeliver: Error?
        var channelToResume: Channel?

        lock.lock()
        if !receivedFrames.isEmpty {
            frameToDeliver = receivedFrames.removeFirst()
            if readPaused && receivedFrames.count <= Self.resumeReadThreshold {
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
            pendingRecv = sendableReply
        }
        lock.unlock()

        if let ch = channelToResume {
            _ = ch.setOption(ChannelOptions.autoRead, value: true)
        }
        if let frame = frameToDeliver {
            sendableReply(frame, nil)
        } else if let error = errorToDeliver {
            sendableReply(nil, error)
        }
    }

    func disconnect(reply: @escaping @Sendable (Error?) -> Void) {
        logger.info("DSI disconnect")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)

        Task {
            let (channelToClose, pending) = self.lock.withLock { () -> (Channel?, (@Sendable (Data?, Error?) -> Void)?) in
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

            if let channelToClose {
                try? await channelToClose.close()
            }

            self.onDisconnected?()
            pending?(nil, DSIHandlerError.disconnected)
            sendableReply(nil)
        }
    }

    // MARK: - Internal Frame Handling

    /// Called by the NIO channel handler when a complete DSI frame is received
    private func handleIncomingFrame(_ frameData: Data) {
        var pendingToDeliver: (@Sendable (Data?, Error?) -> Void)?
        var channelToPause: Channel?

        lock.lock()
        if let pending = pendingRecv {
            pendingRecv = nil
            pendingToDeliver = pending
        } else {
            receivedFrames.append(frameData)
            if !readPaused && receivedFrames.count >= Self.maxQueuedFrames {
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
    private func handleChannelError(_ error: Error?) {
        let pending = lock.withLock { () -> (@Sendable (Data?, Error?) -> Void)? in
            isConnected = false
            readPaused = false
            disconnectError = error ?? DSIHandlerError.connectionLost
            let recv = pendingRecv
            pendingRecv = nil
            return recv
        }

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
    private let onError: @Sendable (Error?) -> Void

    init(onFrame: @escaping @Sendable (Data) -> Void, onError: @escaping @Sendable (Error?) -> Void) {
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
            onError(error)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        onError(nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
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
