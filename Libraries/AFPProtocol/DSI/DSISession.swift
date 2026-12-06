// DSISession.swift
// AfterTalk
//
// Data Stream Interface (DSI) session management
// DSI is the transport layer for AFP over TCP/IP (port 548)
// Cross-platform implementation using SwiftNIO
//
// Pure logic (parsing, building, framing) has been extracted to:
// - DSIPacketBuilder.swift - Packet construction
// - DSIResponseParser.swift - Response parsing
// - DSIFramer.swift - Frame accumulation
// - DSIHeader.swift - Header parsing
// - DSICommand.swift - Command codes
// - DSIError.swift - Error types

import Foundation
import Logging
import NIOCore
import NIOPosix
#if os(macOS)
import os.log
#endif
import Shared
import Utilities

#if os(macOS)
private let dsiLog = OSLog(subsystem: "com.codebutler.aftertalk.dsi", category: "connection")
#endif

/// Manages a DSI connection to an AFP server
public actor DSISession: AFPTransport {
    private let logger = Logger(label: "com.codebutler.aftertalk.fs.dsi")

    // Connection state
    private var channel: Channel?
    private var isConnected = false
    private var requestID: UInt16 = 0

    // Pending request tracking
    private var pendingRequests: [UInt16: CheckedContinuation<DSIResponse, Error>] = [:]
    private var requestTimeoutTasks: [UInt16: Task<Void, Never>] = [:]
    private let requestTimeoutSeconds: TimeInterval = 30.0

    // Server info
    private let host: String
    private let port: UInt16
    private let unixSocketPath: String?

    // Session parameters negotiated during open
    private var serverRequestQuantum: UInt32 = 65536
    private var serverAttentionQuantum: UInt32 = 1024
    private var serverSessionID: UInt32 = 0

    // Background tasks
    private var tickleTask: Task<Void, Never>?

    // Request serialization - Mac OS 9 AFP server doesn't handle pipelining well
    private var requestInFlight = false
    private var waitingRequests: [CheckedContinuation<Void, Never>] = []

    // NIO event loop group
    private let eventLoopGroup: EventLoopGroup

    // Channel handler
    private var receiveHandler: DSIReceiveHandler?

    /// Response from a DSI command
    struct DSIResponse: Sendable {
        let requestID: UInt16
        let errorCode: Int32
        let payload: Data
    }

    // MARK: - Initialization

    public init(host: String, port: UInt16 = 548) {
        self.host = host
        self.port = port
        self.unixSocketPath = nil
        // Use NIO's shared singleton event loop - works better in sandboxed contexts
        self.eventLoopGroup = NIOSingletons.posixEventLoopGroup
    }

    /// Initialize with a Unix domain socket path (for app group proxy communication)
    init(unixSocketPath: String) {
        self.host = "unix"
        self.port = 0
        self.unixSocketPath = unixSocketPath
        self.eventLoopGroup = NIOSingletons.posixEventLoopGroup
    }

    deinit {
        tickleTask?.cancel()
        // Don't shutdown the singleton - it's shared
    }

    // MARK: - Connection Lifecycle

    /// Connect to the AFP server and open a DSI session
    public func connect() async throws {
        guard !isConnected else {
            throw DSIError.alreadyConnected
        }

        // Debug logging that works in FSKit context
        #if os(macOS)
        os_log(.error, log: dsiLog, "DSI: Starting connection to %{public}@:%{public}d", self.host, self.port)
        #endif
        logger.info("Connecting to \(self.host):\(self.port)")

        // Create receive handler that will forward packets and connection/framing errors to us
        let handler = DSIReceiveHandler(
            onPacket: { [weak self] header, payload in
                Task {
                    await self?.handleIncomingPacket(header: header, payload: payload)
                }
            },
            onError: { [weak self] error in
                Task {
                    await self?.handleConnectionError(error)
                }
            }
        )
        self.receiveHandler = handler

        // Configure and connect using NIO
        let bootstrap = ClientBootstrap(group: eventLoopGroup)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelOption(ChannelOptions.connectTimeout, value: .seconds(10))
            .channelInitializer { channel in
                channel.pipeline.addHandler(handler)
            }

        do {
            let channel: Channel
            if let socketPath = unixSocketPath {
                // Connect via Unix domain socket
                #if os(macOS)
                os_log(.error, log: dsiLog, "DSI: Connecting via Unix socket: %{public}@", socketPath)
                #endif
                channel = try await bootstrap.connect(unixDomainSocketPath: socketPath).get()
                self.channel = channel
                isConnected = true
                logger.info("Unix socket connection established: \(socketPath)")
            } else {
                // Connect via TCP
                channel = try await bootstrap.connect(host: host, port: Int(port)).get()
                self.channel = channel
                isConnected = true
                logger.info("TCP connection established with \(self.host)")
            }
        } catch let error as NIOConnectionError {
            // Extract and log the underlying connection errors for debugging
            #if os(macOS)
            os_log(.error, log: dsiLog, "DSI: NIO connection failed to %{public}@:%{public}d", self.host, self.port)
            os_log(.error, log: dsiLog, "DSI: DNS A error: %{public}@", String(describing: error.dnsAError))
            os_log(.error, log: dsiLog, "DSI: DNS AAAA error: %{public}@", String(describing: error.dnsAAAAError))
            os_log(.error, log: dsiLog, "DSI: Connection errors count: %{public}d", error.connectionErrors.count)
            for (i, failure) in error.connectionErrors.enumerated() {
                os_log(.error, log: dsiLog, "DSI: Conn[%d] to %{public}@: %{public}@", i, String(describing: failure.target), String(describing: failure.error))
            }
            #endif
            logger.error("NIO connection failed to \(self.host):\(self.port)")
            throw error
        } catch {
            logger.error("Connection failed: \(error)")
            throw error
        }
    }

    /// Open the DSI session (call after connect and optionally after getServerStatus)
    public func openSession() async throws {
        // Build DSIOpenSession options using the packet builder
        let options = DSIPacketBuilder.openSessionOptions(requestedQuantum: 1024)

        let response = try await sendCommand(.openSession, payload: options)
        if response.errorCode != 0 {
            throw AFPError(code: response.errorCode, payload: response.payload)
        }

        // Parse response options using the response parser
        let result = DSIResponseParser.parseOpenSessionResponse(response.payload)
        serverRequestQuantum = result.serverQuantum
        serverAttentionQuantum = result.attentionQuantum
        serverSessionID = result.sessionID

        // Start tickle timer to keep connection alive
        startTickleTimer()

        logger.info("DSI session established, request quantum: \(self.serverRequestQuantum), attention quantum: \(self.serverAttentionQuantum)")
    }

    /// Disconnect from the server
    public func disconnect() async {
        logger.debug("Disconnecting from \(self.host)")

        // Cancel background tasks first
        tickleTask?.cancel()
        tickleTask = nil

        // Send close session packet (fire and forget - don't wait for response)
        // Classic Mac OS servers often close the connection without responding
        if isConnected, let channel = channel {
            let packet = DSIPacketBuilder.closeSessionPacket()

            var buffer = channel.allocator.buffer(capacity: packet.count)
            buffer.writeBytes(packet)
            channel.writeAndFlush(buffer, promise: nil)
        }

        // Close the connection
        try? await channel?.close()
        channel = nil
        isConnected = false

        // Cancel pending request timeouts and fail pending requests
        failAllPendingRequests(with: DSIError.connectionClosed)

        // Reset request ID for fresh connection
        requestID = 0
    }

    // MARK: - Public Command Interface

    /// Send an AFP command and wait for response
    public func sendAFPCommand(_ commandData: Data) async throws -> Data {
        let response = try await sendCommand(.command, payload: commandData)

        if response.errorCode != 0 {
            throw AFPError(code: response.errorCode, payload: response.payload)
        }

        return response.payload
    }

    /// Send an AFP command with additional write data (for FPWrite)
    public func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        // For DSI Write, the command goes in the header area, data follows
        var payload = Data()
        payload.append(commandData)
        payload.append(writeData)

        let response = try await sendCommand(
            .write,
            payload: payload,
            writeOffset: UInt32(commandData.count)
        )

        if response.errorCode != 0 {
            throw AFPError(code: response.errorCode, payload: response.payload)
        }

        return response.payload
    }

    /// Get server status (FPGetSrvrInfo) without opening a session
    public func getServerStatus() async throws -> Data {
        let response = try await sendCommand(.getStatus, payload: Data())
        if response.errorCode != 0 {
            throw AFPError(code: response.errorCode, payload: response.payload)
        }
        return response.payload
    }

    /// Send a tickle (keep-alive) - fire and forget, no response expected
    private func sendTickle() async throws {
        guard isConnected, let channel = channel else {
            throw DSIError.notConnected
        }

        let reqID = nextRequestID()

        // Build DSI tickle packet using the packet builder
        let packet = DSIPacketBuilder.ticklePacket(requestID: reqID)

        logger.trace("Sending DSI Tickle request \(reqID), 0 bytes")
        debugHexDump("DSI SEND Tickle", packet)

        var buffer = channel.allocator.buffer(capacity: packet.count)
        buffer.writeBytes(packet)

        // Fire and forget - don't wait for response
        try await channel.writeAndFlush(buffer)
    }

    // MARK: - Request Serialization

    /// Wait until no other request is in flight (baton-passing prevents concurrent wakeups)
    private func acquireRequestSlot() async {
        if requestInFlight {
            await withCheckedContinuation { continuation in
                waitingRequests.append(continuation)
            }
        } else {
            requestInFlight = true
        }
    }

    /// Signal that the current request is complete (passes baton directly to next waiter)
    private func releaseRequestSlot() {
        if !waitingRequests.isEmpty {
            let next = waitingRequests.removeFirst()
            next.resume()
        } else {
            requestInFlight = false
        }
    }

    // MARK: - Low-Level DSI Commands

    private func sendCommand(
        _ command: DSICommand,
        payload: Data,
        writeOffset: UInt32 = 0
    ) async throws -> DSIResponse {
        // Serialize requests - Mac OS 9 AFP server doesn't handle pipelining
        await acquireRequestSlot()
        do {
            let response = try await sendCommandInternal(command, payload: payload, writeOffset: writeOffset)
            releaseRequestSlot()
            return response
        } catch {
            releaseRequestSlot()
            throw error
        }
    }

    private func isCredentialBearingCommand(_ command: DSICommand, payload: Data) -> Bool {
        guard command == .command, let afpCode = payload.first else { return false }
        // FPLogin (18), FPLoginCont (19), FPOpenVol (24 - may contain volume password), FPChangePassword (36)
        return afpCode == 18 || afpCode == 19 || afpCode == 24 || afpCode == 36
    }

    private func sendCommandInternal(
        _ command: DSICommand,
        payload: Data,
        writeOffset: UInt32 = 0
    ) async throws -> DSIResponse {
        guard isConnected, let channel = channel else {
            throw DSIError.notConnected
        }
        try Task.checkCancellation()

        let reqID = nextRequestID()

        // Build DSI packet using the packet builder
        let header = DSIPacketBuilder.requestHeader(
            command: command,
            requestID: reqID,
            writeOffset: writeOffset,
            payloadLength: UInt32(payload.count)
        )
        var packet = header
        packet.append(payload)

        logger.trace("Sending DSI \(command) request \(reqID), \(payload.count) bytes")
        if isCredentialBearingCommand(command, payload: payload) {
            logger.trace("DSI SEND \(command): <redacted credential payload, \(payload.count) bytes>")
        } else {
            debugHexDump("DSI SEND \(command)", packet)
        }

        let timeoutNs = UInt64(requestTimeoutSeconds * 1_000_000_000)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Register pending request before sending
                pendingRequests[reqID] = continuation

                // Start per-request timeout task
                requestTimeoutTasks[reqID] = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutNs)
                    await self?.failPendingRequest(reqID, error: DSIError.timeout)
                }

                var buffer = channel.allocator.buffer(capacity: packet.count)
                buffer.writeBytes(packet)

                // Always route write failures back through the actor so continuation is resumed AT MOST ONCE
                channel.writeAndFlush(buffer).whenFailure { [weak self] error in
                    Task {
                        await self?.failPendingRequest(reqID, error: error)
                    }
                }
            }
        } onCancel: { [weak self] in
            Task {
                await self?.failPendingRequest(reqID, error: CancellationError())
            }
        }
    }

    private func nextRequestID() -> UInt16 {
        requestID &+= 1
        if requestID == 0 { requestID = 1 }  // Skip 0
        return requestID
    }

    private func failPendingRequest(_ id: UInt16, error: Error) {
        requestTimeoutTasks.removeValue(forKey: id)?.cancel()
        if let continuation = pendingRequests.removeValue(forKey: id) {
            continuation.resume(throwing: error)
        }
    }

    private func failAllPendingRequests(with error: Error) {
        for (_, task) in requestTimeoutTasks {
            task.cancel()
        }
        requestTimeoutTasks.removeAll()

        for (reqID, continuation) in pendingRequests {
            logger.debug("DSI: Failing pending request \(reqID) with error: \(error)")
            continuation.resume(throwing: error)
        }
        pendingRequests.removeAll()
    }

    // MARK: - Incoming Packet Handling

    private func handleIncomingPacket(header: DSIHeader, payload: Data) async {
        logger.trace("Received DSI \(header.command) (\(header.isReply ? "reply" : "request")) id=\(header.requestID)")

        switch header.command {
        case .tickle:
            // Only respond to server tickle REQUESTS (flags == 0x00), never replies
            guard header.isRequest else { return }
            do {
                try await sendTickle()
                logger.debug("Responded to server tickle")
            } catch {
                logger.warning("Failed to respond to server tickle: \(error)")
            }

        case .attention:
            // Server attention - usually shutdown warning
            handleAttention(payload: payload)

        case .closeSession:
            // Server closed the session
            logger.info("Server closed DSI session")
            await handleConnectionError(DSIError.sessionClosed)

        default:
            // Only match pending requests for DSI replies (flags == 0x01)
            guard header.isReply else {
                logger.warning("Ignoring unexpected DSI request command \(header.command) id=\(header.requestID)")
                return
            }
            requestTimeoutTasks.removeValue(forKey: header.requestID)?.cancel()
            if let continuation = pendingRequests.removeValue(forKey: header.requestID) {
                let response = DSIResponse(
                    requestID: header.requestID,
                    errorCode: Int32(bitPattern: header.errorCode),
                    payload: payload
                )
                continuation.resume(returning: response)
            } else {
                logger.warning("Received response for unknown request \(header.requestID)")
            }
        }
    }

    private func handleAttention(payload: Data) {
        // Parse attention flags using the response parser
        let flags = DSIResponseParser.parseAttentionFlags(payload)

        // Log each flag condition
        for description in DSIResponseParser.describeAttentionFlags(flags) {
            if flags.isShutdownNotification {
                logger.warning("\(description)")
            } else {
                logger.info("\(description)")
            }
        }
    }

    private func handleConnectionError(_ error: Error) async {
        logger.error("DSI handleConnectionError: \(error) (pending requests: \(pendingRequests.count))")
        isConnected = false

        tickleTask?.cancel()
        tickleTask = nil

        failAllPendingRequests(with: error)

        try? await channel?.close()
        channel = nil
    }

    // MARK: - Tickle Timer

    private func startTickleTimer() {
        tickleTask?.cancel()
        tickleTask = Task { [weak self] in
            // Send tickle every 15 seconds to keep connection alive
            // Mac OS 9 AFP servers have ~30 second idle timeout, so 15s gives us margin
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)  // 15 seconds

                if Task.isCancelled { break }
                guard let self else { break }
                guard await self.isConnected else { break }

                do {
                    try await self.sendTickle()
                    self.logger.debug("Sent tickle (fire-and-forget)")
                } catch {
                    self.logger.warning("Tickle failed: \(error)")
                }
            }
        }
    }
}

// MARK: - NIO Channel Handler

/// Channel handler for receiving DSI packets
/// Uses DSIFramer for pure packet extraction logic (no code duplication)
private final class DSIReceiveHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private var framer = DSIFramer()
    private let onPacket: @Sendable (DSIHeader, Data) -> Void
    private let onError: @Sendable (Error) -> Void

    init(
        onPacket: @escaping @Sendable (DSIHeader, Data) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) {
        self.onPacket = onPacket
        self.onError = onError
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var byteBuffer = unwrapInboundIn(data)
        guard let bytes = byteBuffer.readBytes(length: byteBuffer.readableBytes) else {
            return
        }

        // Use DSIFramer for packet extraction (pure, tested logic)
        do {
            let packets = try framer.feed(Data(bytes))
            for packet in packets {
                // Debug logging - reconstruct header bytes for hex dump
                let headerData = DSIPacketBuilder.header(
                    flags: packet.header.flags,
                    command: packet.header.command,
                    requestID: packet.header.requestID,
                    errorOrOffset: packet.header.errorCode,
                    payloadLength: packet.header.totalLength
                )
                debugHexDump("DSI RECV header", headerData)
                if !packet.payload.isEmpty {
                    debugHexDump("DSI RECV payload", packet.payload)
                }
                onPacket(packet.header, packet.payload)
            }
        } catch {
            // Invalid or oversized header - close channel and notify session immediately
            onError(DSIError.invalidHeader)
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        onError(DSIError.connectionClosed)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        onError(error)
        context.close(promise: nil)
    }
}
