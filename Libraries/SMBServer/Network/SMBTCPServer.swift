// SMBTCPServer.swift
// SMBServer
//
// TCP server for SMB2/3 protocol using SwiftNIO

import Foundation
import NIOCore
import NIOPosix
import Logging

/// Framing errors detected on the SMB TCP stream (closes connection)
public enum SMBFramingError: Error, Sendable {
    case invalidNetBIOSMessageType(UInt8)
    case frameTooLarge(UInt32)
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
        serverName: String = "AfterTalk",
        authConfiguration: SMBAuthConfiguration = .guest,
        logger: Logger? = nil
    ) {
        self.host = host
        self.port = port
        self.logger = logger ?? Logger(label: "com.codebutler.aftertalk.smb.server")
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
        let manager = SMBSessionManager(serverName: serverName, logger: logger)
        self.sessionManager = manager
        self.commandHandler = SMBCommandHandler(
            sessionManager: manager,
            authConfiguration: authConfiguration,
            logger: logger
        )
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

        let targetPort = Int(port)
        let sessionMgr = self.sessionManager
        let cmdHandler = self.commandHandler
        let log = self.logger

        let serverBootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        ByteToMessageHandler(SMBFrameDecoder()),
                        MessageToByteHandler(SMBFrameEncoder()),
                        SMBConnectionHandler(
                            sessionManager: sessionMgr,
                            commandHandler: cmdHandler,
                            logger: log
                        )
                    ])
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)

        do {
            let channel = try await serverBootstrap.bind(host: host, port: targetPort).get()
            self.channel = channel
            self.isRunning = true

            if let localAddress = channel.localAddress, let actualPort = localAddress.port {
                self.boundPort = UInt16(actualPort)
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

    /// Stop the server and release all active sessions/backend resources
    public func stop() async throws {
        guard isRunning else { return }

        if let channel = self.channel {
            try? await channel.close()
            self.channel = nil
        }

        // Clean up all remaining connections and close open backend forks
        let remaining = await sessionManager.allConnections()
        for conn in remaining {
            await commandHandler.cleanupConnection(conn)
            _ = await sessionManager.removeConnection(conn.connectionId)
        }
        if let backend = backend {
            await backend.closeAllResources()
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
public enum SMBServerError: Error, Sendable {
    case alreadyRunning
    case notRunning
    case bindFailed(String)
}

// MARK: - Frame Decoder

/// Decodes SMB2 messages from the TCP stream with strict framing & DoS bounds
private final class SMBFrameDecoder: ByteToMessageDecoder {
    typealias InboundOut = ByteBuffer

    func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        guard buffer.readableBytes >= NetBIOSFrameParser.headerSize else {
            return .needMoreData
        }

        let readerIndex = buffer.readerIndex
        guard let headerBytes = buffer.getBytes(at: readerIndex, length: NetBIOSFrameParser.headerSize),
              let header = NetBIOSFrameParser.parseHeader(Data(headerBytes)) else {
            return .needMoreData
        }

        // Reject unknown NetBIOS message types immediately instead of desyncing the stream
        guard header.isSMBMessage || header.isKeepAlive else {
            throw SMBFramingError.invalidNetBIOSMessageType(header.type)
        }

        // Enforce maximum safe frame payload length to prevent OOM DoS
        guard header.length <= NetBIOSFrameParser.maxSafePayloadLength else {
            throw SMBFramingError.frameTooLarge(header.length)
        }

        let totalFrameSize = NetBIOSFrameParser.frameSize(payloadLength: header.length)
        guard buffer.readableBytes >= totalFrameSize else {
            return .needMoreData
        }

        buffer.moveReaderIndex(forwardBy: NetBIOSFrameParser.headerSize)

        guard let messageBuffer = buffer.readSlice(length: Int(header.length)) else {
            return .needMoreData
        }

        if header.isKeepAlive {
            return .continue
        }

        context.fireChannelRead(wrapInboundOut(messageBuffer))
        return .continue
    }
}

// MARK: - Frame Encoder

/// Encodes SMB2 messages with NetBIOS framing
private final class SMBFrameEncoder: MessageToByteEncoder {
    typealias OutboundIn = ByteBuffer

    func encode(data: ByteBuffer, out: inout ByteBuffer) throws {
        guard data.readableBytes <= Int(NetBIOSFrameParser.maxLength) else {
            throw SMBFramingError.frameTooLarge(UInt32(clamping: data.readableBytes))
        }
        let header = NetBIOSFrameEncoder.encodeSessionMessageHeader(payloadLength: data.readableBytes)
        out.writeBytes(header)

        var dataCopy = data
        out.writeBuffer(&dataCopy)
    }
}

// MARK: - Serial Per-Connection Processor

/// Actor that serializes SMB message handling for a single TCP connection, guaranteeing
/// in-order processing and deterministic cleanup on disconnect.
private actor SMBConnectionProcessor {
    private let sessionManager: SMBSessionManager
    private let commandHandler: SMBCommandHandler
    private let logger: Logger
    private var connection: SMBConnection?
    private var isClosed: Bool = false

    init(sessionManager: SMBSessionManager, commandHandler: SMBCommandHandler, logger: Logger) {
        self.sessionManager = sessionManager
        self.commandHandler = commandHandler
        self.logger = logger
    }

    func activate(remoteAddress: String) async {
        guard !isClosed, connection == nil else { return }
        connection = await sessionManager.createConnection(remoteAddress: remoteAddress)
    }

    func process(messageData: Data, remoteAddress: String, channel: Channel) async {
        guard !isClosed else { return }
        if connection == nil {
            connection = await sessionManager.createConnection(remoteAddress: remoteAddress)
        }
        guard let conn = connection else { return }

        do {
            let responseData = try await commandHandler.handleMessage(data: messageData, connection: conn)
            // Per MS-SMB2 3.3.5.16: CANCEL produces empty responseData; MUST NOT write a 0-byte NetBIOS frame
            guard !responseData.isEmpty else { return }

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

    func deactivate() async {
        guard !isClosed else { return }
        isClosed = true
        if let conn = connection {
            connection = nil
            await commandHandler.cleanupConnection(conn)
            _ = await sessionManager.removeConnection(conn.connectionId)
        }
    }
}

// MARK: - Connection Handler

/// SwiftNIO ChannelInboundHandler bridging TCP frames into SMBConnectionProcessor's serial stream
private final class SMBConnectionHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let processor: SMBConnectionProcessor
    private let logger: Logger
    private var remoteAddress: String = "unknown"
    private var continuation: AsyncStream<Event>.Continuation?
    private var consumerTask: Task<Void, Never>?

    private enum Event: Sendable {
        case active(String)
        case message(Data, Channel)
        case inactive
    }

    init(sessionManager: SMBSessionManager, commandHandler: SMBCommandHandler, logger: Logger) {
        self.processor = SMBConnectionProcessor(
            sessionManager: sessionManager,
            commandHandler: commandHandler,
            logger: logger
        )
        self.logger = logger
    }

    func channelActive(context: ChannelHandlerContext) {
        let addr = context.remoteAddress?.description ?? "unknown"
        self.remoteAddress = addr
        logger.info("New SMB connection from \(addr)")

        let (stream, cont) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(64))
        self.continuation = cont
        let proc = self.processor

        self.consumerTask = Task {
            for await event in stream {
                switch event {
                case .active(let remote):
                    await proc.activate(remoteAddress: remote)
                case .message(let data, let ch):
                    await proc.process(messageData: data, remoteAddress: addr, channel: ch)
                case .inactive:
                    await proc.deactivate()
                    return
                }
            }
            await proc.deactivate()
        }

        cont.yield(.active(addr))
    }

    func channelInactive(context: ChannelHandlerContext) {
        logger.info("SMB connection closed")
        continuation?.yield(.inactive)
        continuation?.finish()
        continuation = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        guard let bytes = buffer.readBytes(length: buffer.readableBytes) else {
            return
        }
        continuation?.yield(.message(Data(bytes), context.channel))
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.error("SMB connection error: \(error)")
        context.close(promise: nil)
    }
}
