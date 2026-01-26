// SMBTCPServer.swift
// SMBServer
//
// TCP server for SMB2/3 protocol using SwiftNIO

import Foundation
import NIOCore
import NIOPosix
import Logging

/// NetBIOS session message types
private enum NetBIOSMessageType: UInt8 {
    case sessionMessage = 0x00
    case sessionRequest = 0x81
    case positiveResponse = 0x82
    case negativeResponse = 0x83
    case retargetResponse = 0x84
    case keepAlive = 0x85
}

/// SMB2 TCP server
public actor SMBTCPServer {
    private let group: MultiThreadedEventLoopGroup
    private var channel: Channel?
    private let sessionManager: SMBSessionManager
    private let commandHandler: SMBCommandHandler
    private let logger: Logger

    /// Configuration
    public let port: UInt16
    public let host: String

    /// Server state
    public private(set) var isRunning: Bool = false
    public private(set) var boundPort: UInt16?

    /// Backend for file operations
    private var backend: SMBBackend?

    public init(
        host: String = "127.0.0.1",
        port: UInt16 = 0,
        logger: Logger? = nil
    ) {
        self.host = host
        self.port = port
        self.logger = logger ?? Logger(label: "com.codebutler.aftertalk.smb.server")
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
        self.sessionManager = SMBSessionManager(serverName: "AfterTalk", logger: logger)
        self.commandHandler = SMBCommandHandler(sessionManager: sessionManager, logger: logger)
    }

    /// Set the backend for file operations
    public func setBackend(_ backend: SMBBackend) async {
        self.backend = backend
        await commandHandler.setBackend(backend)
    }

    /// Start the server
    @discardableResult
    public func start() async throws -> UInt16 {
        guard !isRunning else {
            throw SMBServerError.alreadyRunning
        }

        // If port 0, pick a random port in ephemeral range
        let targetPort: Int
        if port == 0 {
            targetPort = Int.random(in: 49152...65535)
        } else {
            targetPort = Int(port)
        }

        let serverBootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandlers([
                    ByteToMessageHandler(SMBFrameDecoder()),
                    MessageToByteHandler(SMBFrameEncoder()),
                    SMBConnectionHandler(
                        sessionManager: self.sessionManager,
                        commandHandler: self.commandHandler,
                        logger: self.logger
                    )
                ])
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)

        do {
            let channel = try await serverBootstrap.bind(host: host, port: targetPort).get()
            self.channel = channel
            self.isRunning = true

            // Get the actual bound port
            if let localAddress = channel.localAddress {
                self.boundPort = UInt16(localAddress.port ?? targetPort)
            } else {
                self.boundPort = UInt16(targetPort)
            }

            logger.info("SMB server listening on \(host):\(boundPort ?? 0)")
            return boundPort ?? UInt16(targetPort)
        } catch {
            logger.error("Failed to start SMB server: \(error)")
            throw error
        }
    }

    /// Stop the server
    public func stop() async throws {
        guard isRunning else { return }

        if let channel = self.channel {
            try await channel.close()
        }

        try await group.shutdownGracefully()
        isRunning = false
        logger.info("SMB server stopped")
    }

    /// Wait for server to close
    public func wait() async throws {
        guard let channel = self.channel else { return }
        try await channel.closeFuture.get()
    }
}

/// Errors from SMB server
public enum SMBServerError: Error {
    case alreadyRunning
    case notRunning
    case bindFailed(String)
}

// MARK: - Frame Decoder

/// Decodes SMB2 messages from the TCP stream
/// SMB2 uses NetBIOS session framing: 1 byte type + 3 bytes length + payload
private final class SMBFrameDecoder: ByteToMessageDecoder {
    typealias InboundOut = ByteBuffer

    func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        // Need at least 4 bytes for the NetBIOS header
        guard buffer.readableBytes >= 4 else {
            return .needMoreData
        }

        // Peek at the header
        let readerIndex = buffer.readerIndex
        guard let byte0 = buffer.getInteger(at: readerIndex, as: UInt8.self),
              let byte1 = buffer.getInteger(at: readerIndex + 1, as: UInt8.self),
              let byte2 = buffer.getInteger(at: readerIndex + 2, as: UInt8.self),
              let byte3 = buffer.getInteger(at: readerIndex + 3, as: UInt8.self) else {
            return .needMoreData
        }

        // Parse NetBIOS header
        // For SMB Direct over TCP: byte0 is 0x00, bytes 1-3 are length (big-endian)
        let messageType = byte0
        let length = (UInt32(byte1) << 16) | (UInt32(byte2) << 8) | UInt32(byte3)

        // Validate message type
        guard messageType == NetBIOSMessageType.sessionMessage.rawValue ||
              messageType == NetBIOSMessageType.keepAlive.rawValue else {
            // Unknown message type - skip it
            buffer.moveReaderIndex(forwardBy: 4)
            return .continue
        }

        // Check if we have the complete message
        guard buffer.readableBytes >= 4 + Int(length) else {
            return .needMoreData
        }

        // Skip the NetBIOS header
        buffer.moveReaderIndex(forwardBy: 4)

        // Read the SMB2 message
        guard let messageBuffer = buffer.readSlice(length: Int(length)) else {
            return .needMoreData
        }

        // Handle keep-alive (empty response)
        if messageType == NetBIOSMessageType.keepAlive.rawValue {
            return .continue
        }

        // Fire the SMB2 message up the pipeline
        context.fireChannelRead(wrapInboundOut(messageBuffer))
        return .continue
    }
}

// MARK: - Frame Encoder

/// Encodes SMB2 messages with NetBIOS framing
private final class SMBFrameEncoder: MessageToByteEncoder {
    typealias OutboundIn = ByteBuffer

    func encode(data: ByteBuffer, out: inout ByteBuffer) throws {
        // Write NetBIOS session header
        let length = UInt32(data.readableBytes)
        out.writeInteger(UInt8(0x00))  // Session message type
        out.writeInteger(UInt8((length >> 16) & 0xFF))
        out.writeInteger(UInt8((length >> 8) & 0xFF))
        out.writeInteger(UInt8(length & 0xFF))

        // Write the SMB2 message
        var dataCopy = data
        out.writeBuffer(&dataCopy)
    }
}

// MARK: - Connection Handler

/// Handles SMB2 connections
/// Note: @unchecked Sendable because NIO handlers operate in single-threaded event loop context
private final class SMBConnectionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let sessionManager: SMBSessionManager
    private let commandHandler: SMBCommandHandler
    private let logger: Logger
    private var connection: SMBConnection?
    private var pendingMessages: [Data] = []

    init(sessionManager: SMBSessionManager, commandHandler: SMBCommandHandler, logger: Logger) {
        self.sessionManager = sessionManager
        self.commandHandler = commandHandler
        self.logger = logger
    }

    func channelActive(context: ChannelHandlerContext) {
        let remoteAddress = context.remoteAddress?.description ?? "unknown"
        logger.info("New SMB connection from \(remoteAddress)")

        // Create connection object - capture values needed for the task
        let sessionMgr = self.sessionManager
        let cmdHandler = self.commandHandler
        let log = self.logger
        let channel = context.channel

        Task { [weak self] in
            let conn = await sessionMgr.createConnection(remoteAddress: remoteAddress)

            // Update connection on the event loop
            channel.eventLoop.execute {
                self?.connection = conn

                // Process any pending messages
                if let pending = self?.pendingMessages, !pending.isEmpty {
                    self?.pendingMessages = []
                    for messageData in pending {
                        self?.processMessage(messageData, connection: conn, commandHandler: cmdHandler, logger: log, channel: channel)
                    }
                }
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        logger.info("SMB connection closed")

        // Clean up connection - capture values needed for the task
        if let connection = self.connection {
            let sessionMgr = self.sessionManager
            let connId = connection.connectionId
            Task {
                await sessionMgr.removeConnection(connId)
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)

        // Extract data from buffer
        guard let bytes = buffer.readBytes(length: buffer.readableBytes) else {
            return
        }
        let messageData = Data(bytes)

        // If connection isn't ready yet, buffer the message
        guard let connection = self.connection else {
            logger.debug("Buffering message while connection initializes")
            pendingMessages.append(messageData)
            return
        }

        // Process the message
        processMessage(messageData, connection: connection, commandHandler: commandHandler, logger: logger, channel: context.channel)
    }

    private func processMessage(_ messageData: Data, connection: SMBConnection, commandHandler: SMBCommandHandler, logger: Logger, channel: Channel) {
        Task {
            do {
                let responseData = try await commandHandler.handleMessage(data: messageData, connection: connection)

                // Write response back on the event loop
                channel.eventLoop.execute {
                    var responseBuffer = channel.allocator.buffer(capacity: responseData.count)
                    responseBuffer.writeBytes(responseData)
                    channel.writeAndFlush(responseBuffer, promise: nil)
                }
            } catch {
                logger.error("Error handling SMB message: \(error)")
                channel.eventLoop.execute {
                    channel.close(promise: nil)
                }
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.error("SMB connection error: \(error)")
        context.close(promise: nil)
    }
}
