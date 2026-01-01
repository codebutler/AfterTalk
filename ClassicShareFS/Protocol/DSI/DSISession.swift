// DSISession.swift
// ClassicShareFS
//
// Data Stream Interface (DSI) session management
// DSI is the transport layer for AFP over TCP/IP (port 548)

import BinaryParsing
import Foundation
import Network
import os.log
import Shared
import Utilities

/// Manages a DSI connection to an AFP server
actor DSISession {
    private let logger = Logger(subsystem: "com.classicshare.fs", category: "DSI")

    // Connection state
    private var connection: NWConnection?
    private var isConnected = false
    private var requestID: UInt16 = 0

    // Pending request tracking
    private var pendingRequests: [UInt16: CheckedContinuation<DSIResponse, Error>] = [:]

    // Server info
    private let host: String
    private let port: UInt16

    // Session parameters negotiated during open
    private var serverAttentionQuantum: UInt32 = 1024
    private var serverSessionID: UInt32 = 0

    // Background tasks
    private var receiveTask: Task<Void, Never>?
    private var tickleTask: Task<Void, Never>?

    /// Response from a DSI command
    struct DSIResponse: Sendable {
        let requestID: UInt16
        let errorCode: Int32
        let payload: Data
    }

    // MARK: - Initialization

    init(host: String, port: UInt16 = 548) {
        self.host = host
        self.port = port
    }

    deinit {
        receiveTask?.cancel()
        tickleTask?.cancel()
    }

    // MARK: - Connection Lifecycle

    /// Connect to the AFP server and open a DSI session
    func connect() async throws {
        guard !isConnected else {
            throw DSIError.alreadyConnected
        }

        logger.info("Connecting to \(self.host):\(self.port)")

        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!
        )

        // Configure TCP parameters
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        // Create connection
        connection = NWConnection(to: endpoint, using: parameters)

        // Wait for connection to be ready (with timeout)
        guard let conn = connection else {
            throw DSIError.notConnected
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { @Sendable in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let resumed = AtomicFlag()
                    conn.stateUpdateHandler = { state in
                        guard !resumed.value else { return }
                        switch state {
                        case .ready:
                            resumed.value = true
                            continuation.resume()
                        case .failed(let error):
                            resumed.value = true
                            continuation.resume(throwing: error)
                        case .cancelled:
                            resumed.value = true
                            continuation.resume(throwing: DSIError.connectionCancelled)
                        case .waiting(let error):
                            // Treat waiting as a connection failure
                            resumed.value = true
                            continuation.resume(throwing: error)
                        default:
                            break
                        }
                    }
                    conn.start(queue: DispatchQueue.global(qos: .userInitiated))
                }
            }

            group.addTask { @Sendable in
                try await Task.sleep(nanoseconds: 10_000_000_000)  // 10 second timeout
                throw DSIError.timeout
            }

            // Wait for first task to complete (either connection or timeout)
            try await group.next()
            group.cancelAll()
        }

        isConnected = true

        // Start receive loop
        receiveTask = Task { await receiveLoop() }

        logger.info("TCP connection established with \(self.host)")
    }

    /// Open the DSI session (call after connect and optionally after getServerStatus)
    func openSession() async throws {
        // Build DSIOpenSession options
        var options = Data()

        // Option 0x01: Request Attention Quantum
        options.append(0x01)                                      // Option type
        options.append(0x04)                                      // Option length
        options.append(contentsOf: UInt32(1024).bigEndianBytes)   // Requested quantum

        let response = try await sendCommand(.openSession, payload: options)

        // Parse response options
        var reader = DataReader(data: response.payload)
        while !reader.isAtEnd {
            guard let optionType = try? reader.readUInt8(),
                  let optionLength = try? reader.readUInt8() else {
                break
            }

            switch optionType {
            case 0x01:  // Attention Quantum
                if optionLength == 4 {
                    serverAttentionQuantum = (try? reader.readUInt32()) ?? 1024
                }
            case 0x02:  // Server Session ID (AFP 3.1+)
                if optionLength == 4 {
                    serverSessionID = (try? reader.readUInt32()) ?? 0
                }
            default:
                try? reader.skip(Int(optionLength))
            }
        }

        // Start tickle timer to keep connection alive
        startTickleTimer()

        logger.info("DSI session established, attention quantum: \(self.serverAttentionQuantum)")
    }

    /// Disconnect from the server
    func disconnect() async {
        logger.debug("Disconnecting from \(self.host)")

        // Cancel background tasks first
        receiveTask?.cancel()
        tickleTask?.cancel()
        receiveTask = nil
        tickleTask = nil

        // Send close session packet (fire and forget - don't wait for response)
        // Classic Mac OS servers often close the connection without responding
        if isConnected, let conn = connection {
            var header = Data(capacity: 16)
            header.append(0x00)  // Flags: Request
            header.append(DSICommand.closeSession.rawValue)
            header.append(contentsOf: UInt16(0).bigEndianBytes)  // Request ID (doesn't matter)
            header.append(contentsOf: UInt32(0).bigEndianBytes)  // Error code
            header.append(contentsOf: UInt32(0).bigEndianBytes)  // Total length
            header.append(contentsOf: UInt32(0).bigEndianBytes)  // Reserved
            conn.send(content: header, completion: .idempotent)
        }

        // Close the connection
        connection?.cancel()
        connection = nil
        isConnected = false

        // Cancel pending requests
        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: DSIError.connectionClosed)
        }
        pendingRequests.removeAll()

        // Reset request ID for fresh connection
        requestID = 0
    }

    private func setConnected(_ value: Bool) {
        isConnected = value
    }


    // MARK: - Public Command Interface

    /// Send an AFP command and wait for response
    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        let response = try await sendCommand(.command, payload: commandData)

        if response.errorCode != 0 {
            throw AFPError(code: response.errorCode, payload: response.payload)
        }

        return response.payload
    }

    /// Send an AFP command with additional write data (for FPWrite)
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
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
    func getServerStatus() async throws -> Data {
        let response = try await sendCommand(.getStatus, payload: Data())
        return response.payload
    }

    // MARK: - Low-Level DSI Commands

    private func sendCommand(
        _ command: DSICommand,
        payload: Data,
        writeOffset: UInt32 = 0
    ) async throws -> DSIResponse {
        guard isConnected, let connection = connection else {
            throw DSIError.notConnected
        }

        let reqID = nextRequestID()

        // Build DSI header (16 bytes)
        var header = Data(capacity: 16)
        header.append(0x00)                                         // Flags: Request
        header.append(command.rawValue)                             // Command
        header.append(contentsOf: reqID.bigEndianBytes)             // Request ID
        header.append(contentsOf: writeOffset.bigEndianBytes)       // Write Offset / Error Code
        header.append(contentsOf: UInt32(payload.count).bigEndianBytes)  // Total Data Length
        header.append(contentsOf: UInt32(0).bigEndianBytes)         // Reserved

        var packet = header
        packet.append(payload)

        logger.debug("Sending DSI \(command) request \(reqID), \(payload.count) bytes")
        debugHexDump("DSI SEND \(command)", packet)

        return try await withCheckedThrowingContinuation { continuation in
            // Register pending request before sending
            pendingRequests[reqID] = continuation

            connection.send(content: packet, completion: .contentProcessed { [weak self] error in
                if let error = error {
                    Task {
                        await self?.removePendingRequest(reqID)
                    }
                    continuation.resume(throwing: error)
                }
                // Response will come through receiveLoop
            })
        }
    }

    private func nextRequestID() -> UInt16 {
        requestID &+= 1
        if requestID == 0 { requestID = 1 }  // Skip 0
        return requestID
    }

    private func removePendingRequest(_ id: UInt16) {
        pendingRequests.removeValue(forKey: id)
    }

    // MARK: - Receive Loop

    private func receiveLoop() async {
        guard let connection = connection else { return }

        while isConnected && !Task.isCancelled {
            do {
                // Read 16-byte DSI header
                let headerData = try await receive(exactly: 16, from: connection)
                debugHexDump("DSI RECV header", headerData)
                let header = try DSIHeader(data: headerData)

                // Read payload if any
                let payload: Data
                if header.totalLength > 0 {
                    payload = try await receive(exactly: Int(header.totalLength), from: connection)
                    debugHexDump("DSI RECV payload", payload)
                } else {
                    payload = Data()
                }

                await handleIncomingPacket(header: header, payload: payload)

            } catch {
                if !Task.isCancelled {
                    logger.error("Receive error: \(error.localizedDescription)")
                    await handleConnectionError(error)
                }
                break
            }
        }
    }

    private func receive(exactly count: Int, from connection: NWConnection) async throws -> Data {
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let data = data, data.count == count {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(throwing: DSIError.connectionClosed)
                } else {
                    continuation.resume(throwing: DSIError.incompleteRead)
                }
            }
        }
    }

    private func handleIncomingPacket(header: DSIHeader, payload: Data) async {
        logger.debug("Received DSI \(header.command) response \(header.requestID)")

        switch header.command {
        case .tickle:
            // Server sent tickle - respond immediately
            do {
                _ = try await sendCommand(.tickle, payload: Data())
            } catch {
                logger.warning("Failed to respond to tickle: \(error.localizedDescription)")
            }

        case .attention:
            // Server attention - usually shutdown warning
            handleAttention(payload: payload)

        case .closeSession:
            // Server closed the session
            logger.info("Server closed DSI session")
            await handleConnectionError(DSIError.sessionClosed)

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
        // Attention flags are in the first 2 bytes
        guard payload.count >= 2 else { return }

        let flags = payload.readUInt16(at: 0)

        if flags & 0x8000 != 0 {
            logger.warning("Server shutting down!")
        }
        if flags & 0x4000 != 0 {
            logger.warning("Server going down for maintenance")
        }
        if flags & 0x2000 != 0 {
            logger.info("Server message available")
        }
        if flags & 0x1000 != 0 {
            logger.warning("Disconnect requested")
        }
    }

    private func handleConnectionError(_ error: Error) async {
        isConnected = false

        // Cancel pending requests
        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: error)
        }
        pendingRequests.removeAll()

        connection?.cancel()
    }

    // MARK: - Tickle Timer

    private func startTickleTimer() {
        tickleTask = Task {
            // Send tickle every 30 seconds to keep connection alive
            while !Task.isCancelled && isConnected {
                try? await Task.sleep(nanoseconds: 30_000_000_000)  // 30 seconds

                if Task.isCancelled { break }

                do {
                    _ = try await sendCommand(.tickle, payload: Data())
                    logger.debug("Sent tickle")
                } catch {
                    logger.warning("Tickle failed: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - DSI Protocol Types

/// DSI command codes
enum DSICommand: UInt8, CustomStringConvertible {
    case closeSession = 1
    case command = 2
    case getStatus = 3
    case openSession = 4
    case tickle = 5
    case write = 6
    case attention = 8

    var description: String {
        switch self {
        case .closeSession: return "CloseSession"
        case .command: return "Command"
        case .getStatus: return "GetStatus"
        case .openSession: return "OpenSession"
        case .tickle: return "Tickle"
        case .write: return "Write"
        case .attention: return "Attention"
        }
    }
}

/// Parsed DSI header (16 bytes)
struct DSIHeader {
    let flags: UInt8
    let command: DSICommand
    let requestID: UInt16
    let errorCode: UInt32      // Also used as write offset for write requests
    let totalLength: UInt32
    let reserved: UInt32

    var isRequest: Bool { flags == 0x00 }
    var isReply: Bool { flags == 0x01 }

    /// Parse from raw data
    init(data: Data) throws {
        guard data.count >= 16 else {
            throw DSIError.invalidHeader
        }

        do {
            self = try data.withParserSpan { span in
                try DSIHeader(parsing: &span)
            }
        } catch let error as DSIError {
            throw error
        } catch {
            throw DSIError.invalidHeader
        }
    }

    /// Parse from a ParserSpan (swift-binary-parsing)
    init(parsing input: inout ParserSpan) throws {
        self.flags = try UInt8(parsing: &input)

        let commandByte = try UInt8(parsing: &input)
        guard let cmd = DSICommand(rawValue: commandByte) else {
            throw DSIError.unknownCommand(commandByte)
        }
        self.command = cmd

        self.requestID = try UInt16(parsingBigEndian: &input)
        self.errorCode = try UInt32(parsingBigEndian: &input)
        self.totalLength = try UInt32(parsingBigEndian: &input)
        self.reserved = try UInt32(parsingBigEndian: &input)
    }
}

// MARK: - DSI Errors

enum DSIError: Error, LocalizedError {
    case notConnected
    case alreadyConnected
    case connectionCancelled
    case connectionClosed
    case sessionClosed
    case invalidHeader
    case unknownCommand(UInt8)
    case incompleteRead
    case timeout

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to server"
        case .alreadyConnected:
            return "Already connected"
        case .connectionCancelled:
            return "Connection was cancelled"
        case .connectionClosed:
            return "Connection closed by server"
        case .sessionClosed:
            return "DSI session closed by server"
        case .invalidHeader:
            return "Invalid DSI header"
        case .unknownCommand(let cmd):
            return "Unknown DSI command: \(cmd)"
        case .incompleteRead:
            return "Incomplete data read from server"
        case .timeout:
            return "Request timed out"
        }
    }
}

// MARK: - Thread-safe Flag

/// A thread-safe boolean flag for Swift 6 concurrency
private final class AtomicFlag: @unchecked Sendable {
    private var _value = false
    private let lock = NSLock()

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _value = newValue
        }
    }
}
