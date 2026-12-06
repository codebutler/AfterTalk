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

    /// NIO channel for the TCP connection
    private var channel: Channel?

    /// Queue of received complete frames waiting to be delivered via recv()
    private var receivedFrames: [Data] = []

    /// Pending recv() reply callback waiting for the next frame
    private var pendingRecv: (@Sendable (Data?, Error?) -> Void)?

    /// Whether we're connected
    private var isConnected = false

    /// Error that caused disconnection (if any)
    private var disconnectError: Error?

    /// Lock for thread-safe access to frame queue and pending recv
    private let lock = NSLock()

    // MARK: - AfterTalkDSIProtocol

    func connect(host: String, port: UInt16, reply: @escaping (Error?) -> Void) {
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
                self.channel = channel
                self.isConnected = true
                self.logger.info("DSI connected to \(host):\(port)")
                sendableReply(nil)
            } catch {
                self.logger.error("DSI connect failed: \(error)")
                sendableReply(error)
            }
        }
    }

    func sendFrame(_ frame: Data, reply: @escaping (Error?) -> Void) {
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)

        guard let channel = channel, isConnected else {
            sendableReply(DSIHandlerError.notConnected)
            return
        }

        var buffer = channel.allocator.buffer(capacity: frame.count)
        buffer.writeBytes(frame)

        channel.writeAndFlush(buffer).whenComplete { result in
            switch result {
            case .success:
                sendableReply(nil)
            case .failure(let error):
                sendableReply(error)
            }
        }
    }

    func recvFrame(reply: @escaping (Data?, Error?) -> Void) {
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Data?, Error?) -> Void).self)

        lock.lock()

        // If we have a queued frame, deliver it immediately
        if !receivedFrames.isEmpty {
            let frame = receivedFrames.removeFirst()
            lock.unlock()
            sendableReply(frame, nil)
            return
        }

        // If disconnected with error, report it
        if let error = disconnectError {
            lock.unlock()
            sendableReply(nil, error)
            return
        }

        // If disconnected cleanly, report nil
        if !isConnected {
            lock.unlock()
            sendableReply(nil, DSIHandlerError.notConnected)
            return
        }

        // Only one recv() can be pending at a time
        if pendingRecv != nil {
            lock.unlock()
            sendableReply(nil, DSIHandlerError.recvAlreadyPending)
            return
        }

        // Store callback to be invoked when next frame arrives
        pendingRecv = sendableReply
        lock.unlock()
    }

    func disconnect(reply: @escaping (Error?) -> Void) {
        logger.info("DSI disconnect")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)

        Task {
            if let channel = self.channel {
                try? await channel.close()
            }
            self.channel = nil
            self.isConnected = false

            // Wake up any pending recv
            let pending = self.lock.withLock {
                let recv = self.pendingRecv
                self.pendingRecv = nil
                return recv
            }

            pending?(nil, DSIHandlerError.disconnected)
            sendableReply(nil)
        }
    }

    // MARK: - Internal Frame Handling

    /// Called by the NIO channel handler when a complete DSI frame is received
    private func handleIncomingFrame(_ frameData: Data) {
        lock.lock()

        // If there's a pending recv(), deliver immediately
        if let pending = pendingRecv {
            pendingRecv = nil
            lock.unlock()
            pending(frameData, nil)
            return
        }

        // Otherwise queue it
        receivedFrames.append(frameData)
        lock.unlock()
    }

    /// Called when the channel encounters an error or closes
    private func handleChannelError(_ error: Error?) {
        lock.lock()
        isConnected = false
        disconnectError = error ?? DSIHandlerError.connectionLost

        let pending = pendingRecv
        pendingRecv = nil
        lock.unlock()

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
