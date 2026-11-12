// DSISession.swift
// AfterTalk
//
// Data Stream Interface (DSI) session management
// DSI is the transport layer for AFP over TCP/IP (port 548)
//
// Uses DSIFrameTransport for I/O abstraction - works with both direct
// NIO (NIODSIFrameTransport) and XPC proxy (XPCDSIFrameTransport).
//
// Pure logic (parsing, building, framing) has been extracted to:
// - DSIPacketBuilder.swift - Packet construction
// - DSIResponseParser.swift - Response parsing
// - DSIFramer.swift - Frame accumulation
// - DSIHeader.swift - Header parsing
// - DSICommand.swift - Command codes
// - DSIError.swift - Error types

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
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

    // Frame transport for I/O
    private let frameTransport: any DSIFrameTransport

    // Connection state
    private var isConnected = false
    private var requestID: UInt16 = 0

    // Pending request tracking
    private var pendingRequests: [UInt16: CheckedContinuation<DSIResponse, Error>] = [:]

    // Session parameters negotiated during open
    private var serverAttentionQuantum: UInt32 = 1024
    private var serverSessionID: UInt32 = 0

    // Background tasks
    private var tickleTask: Task<Void, Never>?
    private var recvTask: Task<Void, Never>?

    // Request serialization - Mac OS 9 AFP server doesn't handle pipelining well
    private var requestInFlight = false
    private var waitingRequests: [CheckedContinuation<Void, Never>] = []

    /// Response from a DSI command
    struct DSIResponse: Sendable {
        let requestID: UInt16
        let errorCode: Int32
        let payload: Data
    }

    // MARK: - Initialization

    /// Initialize with a DSIFrameTransport (generic - works with any transport)
    public init(frameTransport: any DSIFrameTransport) {
        self.frameTransport = frameTransport
    }

    #if !os(WASI)
    /// Initialize with host/port (uses NIODSIFrameTransport for direct TCP)
    public init(host: String, port: UInt16 = 548) {
        self.frameTransport = NIODSIFrameTransport(host: host, port: port)
    }

    /// Initialize with a Unix domain socket path
    init(unixSocketPath: String) {
        self.frameTransport = NIODSIFrameTransport(unixSocketPath: unixSocketPath)
    }
    #endif

    deinit {
        tickleTask?.cancel()
        recvTask?.cancel()
    }

    // MARK: - Connection Lifecycle

    /// Connect to the AFP server
    public func connect() async throws {
        guard !isConnected else {
            throw DSIError.alreadyConnected
        }

        #if os(macOS)
        os_log(.error, log: dsiLog, "DSI: Starting connection via frame transport")
        #endif
        logger.info("Connecting via frame transport")

        try await frameTransport.connect()
        isConnected = true

        // Start background recv loop to process incoming frames
        startRecvLoop()

        logger.info("Connection established")
    }

    /// Open the DSI session (call after connect and optionally after getServerStatus)
    public func openSession() async throws {
        // Build DSIOpenSession options using the packet builder
        let options = DSIPacketBuilder.openSessionOptions(requestedQuantum: 1024)

        let response = try await sendCommand(.openSession, payload: options)

        // Parse response options using the response parser
        let result = DSIResponseParser.parseOpenSessionResponse(response.payload)
        serverAttentionQuantum = result.attentionQuantum
        serverSessionID = result.sessionID

        // Start tickle timer to keep connection alive
        startTickleTimer()

        logger.info("DSI session established, attention quantum: \(self.serverAttentionQuantum)")
    }

    /// Disconnect from the server
    public func disconnect() async {
        logger.debug("Disconnecting")

        // Cancel background tasks first
        tickleTask?.cancel()
        tickleTask = nil
        recvTask?.cancel()
        recvTask = nil

        // Send close session packet (fire and forget)
        if isConnected {
            let packet = DSIPacketBuilder.closeSessionPacket()
            try? await frameTransport.send(packet)
        }

        // Close the connection
        await frameTransport.disconnect()
        isConnected = false

        // Cancel pending requests
        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: DSIError.connectionClosed)
        }
        pendingRequests.removeAll()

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
            throw AFPError(code: response.errorCode)
        }

        return response.payload
    }

    /// Get server status (FPGetSrvrInfo) without opening a session
    public func getServerStatus() async throws -> Data {
        let response = try await sendCommand(.getStatus, payload: Data())
        return response.payload
    }

    /// Send a tickle (keep-alive) - fire and forget, no response expected
    private func sendTickle() async throws {
        guard isConnected else {
            throw DSIError.notConnected
        }

        let reqID = nextRequestID()

        // Build DSI tickle packet using the packet builder
        let packet = DSIPacketBuilder.ticklePacket(requestID: reqID)

        logger.trace("Sending DSI Tickle request \(reqID), 0 bytes")
        debugHexDump("DSI SEND Tickle", packet)

        // Fire and forget - don't wait for response
        try await frameTransport.send(packet)
    }

    // MARK: - Request Serialization

    /// Wait until no other request is in flight
    private func acquireRequestSlot() async {
        if requestInFlight {
            await withCheckedContinuation { continuation in
                waitingRequests.append(continuation)
            }
        }
        requestInFlight = true
    }

    /// Signal that the current request is complete
    private func releaseRequestSlot() {
        requestInFlight = false
        if !waitingRequests.isEmpty {
            let next = waitingRequests.removeFirst()
            next.resume()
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

    private func sendCommandInternal(
        _ command: DSICommand,
        payload: Data,
        writeOffset: UInt32 = 0
    ) async throws -> DSIResponse {
        guard isConnected else {
            throw DSIError.notConnected
        }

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
        debugHexDump("DSI SEND \(command)", packet)

        return try await withCheckedThrowingContinuation { continuation in
            // Register pending request before sending
            pendingRequests[reqID] = continuation

            // Send via frame transport
            Task {
                do {
                    try await frameTransport.send(packet)
                } catch {
                    if let cont = pendingRequests.removeValue(forKey: reqID) {
                        cont.resume(throwing: error)
                    }
                }
            }
            // Response will come through the recv loop
        }
    }

    private func nextRequestID() -> UInt16 {
        requestID &+= 1
        if requestID == 0 { requestID = 1 }  // Skip 0
        return requestID
    }

    // MARK: - Receive Loop

    /// Background task that continuously receives frames from the transport
    /// and dispatches them to the appropriate handler
    private func startRecvLoop() {
        recvTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }

                do {
                    let frameData = try await self.frameTransport.recv()
                    await self.handleIncomingFrame(frameData)
                } catch {
                    if !Task.isCancelled {
                        await self.handleConnectionError(error)
                    }
                    break
                }
            }
        }
    }

    /// Process an incoming DSI frame
    private func handleIncomingFrame(_ frameData: Data) {
        // Parse the DSI header from the frame
        guard let header = try? DSIHeader(data: frameData) else {
            logger.warning("Received invalid DSI frame (\(frameData.count) bytes)")
            return
        }

        let payloadStart = DSIHeader.size
        let payload = frameData.count > payloadStart
            ? Data(frameData[payloadStart...])
            : Data()

        logger.trace("Received DSI \(header.command) response \(header.requestID)")
        debugHexDump("DSI RECV header", Data(frameData.prefix(DSIHeader.size)))
        if !payload.isEmpty {
            debugHexDump("DSI RECV payload", payload)
        }

        switch header.command {
        case .tickle:
            // Server sent tickle - respond immediately
            Task {
                do {
                    try await sendTickle()
                    logger.debug("Responded to server tickle")
                } catch {
                    logger.warning("Failed to respond to server tickle: \(error)")
                }
            }

        case .attention:
            // Server attention - usually shutdown warning
            handleAttention(payload: payload)

        case .closeSession:
            // Server closed the session
            logger.info("Server closed DSI session")
            Task { await handleConnectionError(DSIError.sessionClosed) }

        default:
            // Response to our request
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
        logger.critical("DSI handleConnectionError: \(error) (pending requests: \(pendingRequests.count))")
        isConnected = false

        // Cancel pending requests
        for (reqID, continuation) in pendingRequests {
            logger.critical("DSI: Cancelling pending request \(reqID) with error: \(error)")
            continuation.resume(throwing: error)
        }
        pendingRequests.removeAll()

        logger.critical("DSI handleConnectionError: Connection closed")
    }

    // MARK: - Tickle Timer

    private func startTickleTimer() {
        tickleTask = Task {
            // Send tickle every 15 seconds to keep connection alive
            // Mac OS 9 AFP servers have ~30 second idle timeout, so 15s gives us margin
            while !Task.isCancelled && isConnected {
                try? await Task.sleep(nanoseconds: 15_000_000_000)  // 15 seconds

                if Task.isCancelled { break }

                do {
                    try await sendTickle()
                    logger.debug("Sent tickle (fire-and-forget)")
                } catch {
                    logger.warning("Tickle failed: \(error)")
                }
            }
        }
    }
}
