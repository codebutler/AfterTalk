// ASPServer.swift
// ClassicShareCLI
//
// ASP (AppleTalk Session Protocol) server transport for EtherTalk connections.
// Inverts the ASPClient logic to accept incoming connections.

import Foundation
import AppleTalkCore
import Logging

// MARK: - Error Types

enum ASPServerError: Error {
    case sessionClosed
    case noTransaction
    case timeout
}

// MARK: - ATP Constants

enum ATPConstants {
    static let protocolType: UInt8 = 0x03
    static let headerSize = 8
    static let requestControl: UInt8 = 0x40
    static let responseControl: UInt8 = 0x80
    static let releaseControl: UInt8 = 0xC0
    static let controlMask: UInt8 = 0xC0
    static let exactlyOnceBit: UInt8 = 0x20
    static let endOfMessageBit: UInt8 = 0x10
    static let bitmapSingle: UInt8 = 0x01

    static func requestControl(exactlyOnce: Bool) -> UInt8 {
        requestControl | (exactlyOnce ? exactlyOnceBit : 0)
    }
}

// MARK: - ASP Constants

enum ASPConstants {
    static let functionClose: UInt8 = 1
    static let functionCommand: UInt8 = 2
    static let functionGetStatus: UInt8 = 3
    static let functionOpen: UInt8 = 4
    static let functionTickle: UInt8 = 5
    static let functionWrite: UInt8 = 6
    static let functionWriteContinue: UInt8 = 7
    static let version: UInt16 = 0x0100
}

// MARK: - ATP Header

struct ATPHeader {
    let control: UInt8
    let bitmapOrSeq: UInt8
    let transactionID: UInt16
    let userBytes: UInt32
    let payload: Data
}

// MARK: - Helper Functions

/// Build an ATP response packet
func buildATPResponse(transactionID: UInt16, userBytes: UInt32, payload: Data, endOfMessage: Bool) -> Data {
    var control = ATPConstants.responseControl
    if endOfMessage {
        control |= ATPConstants.endOfMessageBit
    }

    var header = Data(capacity: ATPConstants.headerSize + payload.count)
    header.append(control)
    header.append(0) // sequence
    header.append(UInt8((transactionID >> 8) & 0xFF))
    header.append(UInt8(transactionID & 0xFF))
    header.append(UInt8((userBytes >> 24) & 0xFF))
    header.append(UInt8((userBytes >> 16) & 0xFF))
    header.append(UInt8((userBytes >> 8) & 0xFF))
    header.append(UInt8(userBytes & 0xFF))
    header.append(payload)
    return header
}

/// ASP server for AppleTalk (EtherTalk) connections
public actor ASPServer: AFPServerTransport {
    private let logger = Logger(label: "com.classicshare.aspserver")

    public let serverName: String
    private let io: AppleTalkDatagramIO
    private let localAddress: AppleTalkAddress
    private let slsSocket: UInt8 = 250  // Server Listening Socket (AFP uses 250)

    // Session management
    private var sessions: [UInt8: ASPServerSessionImpl] = [:]
    private var nextSessionID: UInt8 = 1

    // Server info for GetStatus
    private var serverInfoPayload: Data = Data()

    // Continuation for yielding new sessions
    private var sessionContinuation: AsyncStream<any AFPServerSession>.Continuation?

    private var isRunning = false
    private var readTask: Task<Void, Never>?

    public init(
        name: String,
        interface: String,
        localNode: UInt8,
        network: UInt16 = 0xFF00,
        ioFactory: (() throws -> AppleTalkDatagramIO)? = nil
    ) async throws {
        self.serverName = name

        if let factory = ioFactory {
            self.io = try factory()
        } else {
            self.io = LocalAppleTalkService()
        }

        try await io.open(interface: interface, promiscuous: true)
        try await io.setLocalAddress(network: network, node: localNode)

        self.localAddress = AppleTalkAddress(network: network, node: localNode, socket: slsSocket)

        logger.info("ASPServer initialized on \(network).\(localNode):\(slsSocket)")
    }

    public nonisolated var incomingSessions: AsyncStream<any AFPServerSession> {
        AsyncStream { continuation in
            Task { await self.setSessionContinuation(continuation) }
        }
    }

    private func setSessionContinuation(_ continuation: AsyncStream<any AFPServerSession>.Continuation) {
        self.sessionContinuation = continuation
    }

    /// Set the server info payload (built by AFPServer)
    public func setServerInfo(_ payload: Data) {
        self.serverInfoPayload = payload
    }

    public func startListening() async throws {
        guard !isRunning else { return }
        isRunning = true

        // Start our packet handler loop
        readTask = Task { await self.runServerLoop() }

        logger.info("ASPServer started listening on \(localAddress.network).\(localAddress.node):\(localAddress.socket)")
    }

    public func stopListening() async {
        isRunning = false
        readTask?.cancel()
        readTask = nil

        // Close all sessions
        for (_, session) in sessions {
            await session.close()
        }
        sessions.removeAll()

        await io.close()

        sessionContinuation?.finish()
        logger.info("ASPServer stopped")
    }

    public func handleGetStatus() async throws -> Data {
        return serverInfoPayload
    }

    // MARK: - Server Loop

    private func runServerLoop() async {
        while isRunning && !Task.isCancelled {
            do {
                if let datagram = try await io.readDDP() {
                    await handleDatagram(datagram)
                }
            } catch {
                if !Task.isCancelled {
                    logger.error("Read error: \(error)")
                }
            }
        }
    }

    private func handleDatagram(_ datagram: AppleTalkDatagram) async {
        // Only handle ATP packets to our SLS socket
        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.destinationSocket == slsSocket || isSessionSocket(datagram.destinationSocket) else {
            return
        }

        guard let header = parseATPHeader(datagram.payload) else { return }

        // Check if it's a request
        guard (header.control & ATPConstants.controlMask) == ATPConstants.requestControl else {
            // Check if it's a response for a pending WriteContinue
            if (header.control & ATPConstants.controlMask) == ATPConstants.responseControl {
                await handleWriteContinueResponse(header: header, from: datagram)
            }
            return
        }

        let function = UInt8(header.userBytes >> 24)

        switch function {
        case ASPConstants.functionGetStatus:
            await handleGetStatusRequest(header: header, from: datagram)

        case ASPConstants.functionOpen:
            await handleOpenSession(header: header, from: datagram)

        case ASPConstants.functionCommand, ASPConstants.functionWrite:
            await handleCommand(header: header, from: datagram)

        case ASPConstants.functionTickle:
            await handleTickle(header: header, from: datagram)

        case ASPConstants.functionClose:
            await handleCloseSession(header: header, from: datagram)

        default:
            logger.debug("Unknown ASP function: \(function)")
        }
    }

    private func isSessionSocket(_ socket: UInt8) -> Bool {
        // For simplicity, we use SLS for all sessions
        // In a more complete implementation, each session could have its own socket
        return socket == slsSocket
    }

    // MARK: - Request Handlers

    private func handleGetStatusRequest(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        logger.debug("GetStatus request from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        // Build response with server info
        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: 0,  // No error
            payload: serverInfoPayload,
            endOfMessage: true
        )

        do {
            try await sendDDP(to: destination, payload: response)
        } catch {
            logger.error("Failed to send GetStatus response: \(error)")
        }
    }

    private func handleOpenSession(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let wssSocket = UInt8((header.userBytes >> 16) & 0xFF)
        let version = UInt16(header.userBytes & 0xFFFF)

        logger.debug("OpenSession from \(datagram.sourceNet).\(datagram.sourceNode):\(wssSocket) version=0x\(String(format: "%04X", version))")

        // Allocate session ID
        let sessionID = allocateSessionID()
        guard sessionID != 0 else {
            // Too many sessions
            await sendOpenSessionError(
                transactionID: header.transactionID,
                to: datagram,
                errorCode: -1074  // aspTooManySessions
            )
            return
        }

        let clientAddress = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: wssSocket
        )

        // Create session
        let session = ASPServerSessionImpl(
            sessionID: sessionID,
            clientAddress: clientAddress,
            server: self
        )
        sessions[sessionID] = session

        // Send OpenSession response: SSS (byte 0), SessionID (byte 1), Error (bytes 2-3)
        let responseUserBytes: UInt32 = UInt32(slsSocket) << 24 | UInt32(sessionID) << 16 | 0

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: responseUserBytes,
            payload: Data(),
            endOfMessage: true
        )

        do {
            try await sendDDP(to: destination, payload: response)
            logger.info("Session \(sessionID) opened for client \(clientAddress.node):\(clientAddress.socket)")

            // Yield the session
            sessionContinuation?.yield(session)
        } catch {
            logger.error("Failed to send OpenSession response: \(error)")
            sessions.removeValue(forKey: sessionID)
        }
    }

    private func sendOpenSessionError(transactionID: UInt16, to datagram: AppleTalkDatagram, errorCode: Int16) async {
        let responseUserBytes: UInt32 = UInt32(UInt16(bitPattern: errorCode))
        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        let response = buildATPResponse(
            transactionID: transactionID,
            userBytes: responseUserBytes,
            payload: Data(),
            endOfMessage: true
        )

        try? await sendDDP(to: destination, payload: response)
    }

    private func handleCommand(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let function = UInt8(header.userBytes >> 24)
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)
        let sequence = UInt16(header.userBytes & 0xFFFF)

        guard let session = sessions[sessionID] else {
            logger.warning("Command for unknown session \(sessionID)")
            return
        }

        // Determine if this is a Write command (function 6) vs Command (function 2)
        let isWrite = (function == ASPConstants.functionWrite)

        // For Write, the payload may have a 2-byte CBSize prefix
        var commandPayload = header.payload
        if isWrite && commandPayload.count >= 2 {
            // Skip CBSize prefix (2 bytes)
            let cbSize = Int(commandPayload[0]) << 8 | Int(commandPayload[1])
            if cbSize <= commandPayload.count - 2 {
                commandPayload = commandPayload.subdata(in: 2..<(2 + cbSize))
            } else {
                // No CBSize prefix (Mac OS 9 style)
                commandPayload = header.payload
            }
        }

        logger.debug("ASP \(isWrite ? "Write" : "Command") session=\(sessionID) seq=\(sequence) payload=\(commandPayload.count) bytes")

        // Queue command for the session to handle
        let source = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        await session.queueCommand(
            transactionID: header.transactionID,
            sequence: sequence,
            payload: commandPayload,
            isWrite: isWrite,
            source: source
        )
    }

    private func handleTickle(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)

        logger.trace("Tickle from session \(sessionID)")

        // Echo back the userBytes
        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: header.userBytes,
            payload: Data(),
            endOfMessage: true
        )

        try? await sendDDP(to: destination, payload: response)
    }

    private func handleCloseSession(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)

        logger.info("CloseSession for session \(sessionID)")

        // Send response first
        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: 0,
            payload: Data(),
            endOfMessage: true
        )

        try? await sendDDP(to: destination, payload: response)

        // Remove session
        if let session = sessions.removeValue(forKey: sessionID) {
            await session.markClosed()
        }
    }

    // MARK: - WriteContinue Support

    private func handleWriteContinueResponse(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        // Find the session that's waiting for this response
        for (_, session) in sessions {
            if await session.handleWriteContinueResponse(transactionID: header.transactionID, payload: header.payload) {
                return
            }
        }
    }

    // MARK: - Session Support Methods (called by ASPServerSessionImpl)

    func sendResponse(
        to destination: AppleTalkAddress,
        transactionID: UInt16,
        errorCode: Int32,
        payload: Data
    ) async throws {
        let userBytes = UInt32(bitPattern: errorCode)
        let response = buildATPResponse(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: payload,
            endOfMessage: true
        )
        try await sendDDP(to: destination, payload: response)
    }

    func sendWriteContinue(
        to destination: AppleTalkAddress,
        sessionID: UInt8,
        sequence: UInt16,
        bufferSize: Int
    ) async throws -> UInt16 {
        let userBytes = UInt32(ASPConstants.functionWriteContinue) << 24 |
                        UInt32(sessionID) << 16 |
                        UInt32(sequence)

        // WriteContinue payload is 2-byte buffer size
        var payload = Data()
        payload.append(UInt8((bufferSize >> 8) & 0xFF))
        payload.append(UInt8(bufferSize & 0xFF))

        let transactionID = UInt16.random(in: 1...65535)

        var packet = Data()
        packet.append(ATPConstants.requestControl(exactlyOnce: true))
        packet.append(ATPConstants.bitmapSingle)
        packet.append(UInt8((transactionID >> 8) & 0xFF))
        packet.append(UInt8(transactionID & 0xFF))
        packet.append(UInt8((userBytes >> 24) & 0xFF))
        packet.append(UInt8((userBytes >> 16) & 0xFF))
        packet.append(UInt8((userBytes >> 8) & 0xFF))
        packet.append(UInt8(userBytes & 0xFF))
        packet.append(payload)

        try await sendDDP(to: destination, payload: packet)

        return transactionID
    }

    // MARK: - Helpers

    private func sendDDP(to destination: AppleTalkAddress, payload: Data) async throws {
        try await io.sendDDP(
            destination: destination,
            sourceSocket: slsSocket,
            protocolType: ATPConstants.protocolType,
            payload: payload
        )
    }

    private func allocateSessionID() -> UInt8 {
        let startID = nextSessionID
        repeat {
            let id = nextSessionID
            nextSessionID = nextSessionID &+ 1
            if nextSessionID == 0 { nextSessionID = 1 }

            if sessions[id] == nil {
                return id
            }
        } while nextSessionID != startID

        return 0  // No available IDs
    }

    private func parseATPHeader(_ data: Data) -> ATPHeader? {
        guard data.count >= ATPConstants.headerSize else { return nil }
        let control = data[0]
        let bitmapOrSeq = data[1]
        let tid = UInt16(data[2]) << 8 | UInt16(data[3])
        let userBytes = UInt32(data[4]) << 24 | UInt32(data[5]) << 16 | UInt32(data[6]) << 8 | UInt32(data[7])
        let payload = data.subdata(in: 8..<data.count)
        return ATPHeader(control: control, bitmapOrSeq: bitmapOrSeq, transactionID: tid, userBytes: userBytes, payload: payload)
    }
}

// MARK: - ASP Server Session Implementation

actor ASPServerSessionImpl: AFPServerSession {
    private let logger = Logger(label: "com.classicshare.aspsession")

    public nonisolated let sessionID: UInt8
    public nonisolated var clientDescription: String { "\(clientAddress.network).\(clientAddress.node):\(clientAddress.socket)" }

    private let clientAddress: AppleTalkAddress
    private weak var server: ASPServer?
    private var isClosed = false

    // Pending commands queue
    private var pendingCommands: [PendingCommand] = []
    private var commandContinuation: CheckedContinuation<PendingCommand?, Never>?

    // WriteContinue tracking
    private var writeContinueWaiters: [UInt16: CheckedContinuation<Data, Error>] = [:]

    struct PendingCommand {
        let transactionID: UInt16
        let sequence: UInt16
        let payload: Data
        let isWrite: Bool
        let source: AppleTalkAddress
    }

    init(sessionID: UInt8, clientAddress: AppleTalkAddress, server: ASPServer) {
        self.sessionID = sessionID
        self.clientAddress = clientAddress
        self.server = server
    }

    public func receiveCommand() async throws -> AFPIncomingCommand {
        while !isClosed {
            // Check for pending command
            if !pendingCommands.isEmpty {
                let cmd = pendingCommands.removeFirst()
                return await processCommand(cmd)
            }

            // Wait for next command
            let command = await withCheckedContinuation { (continuation: CheckedContinuation<PendingCommand?, Never>) in
                self.commandContinuation = continuation
            }

            guard let cmd = command else {
                throw ASPServerError.sessionClosed
            }

            return await processCommand(cmd)
        }

        throw ASPServerError.sessionClosed
    }

    private func processCommand(_ cmd: PendingCommand) async -> AFPIncomingCommand {
        // Extract AFP command code (first byte of payload)
        let commandCode = cmd.payload.isEmpty ? 0 : cmd.payload[0]
        let afpPayload = cmd.payload

        var writeData: Data? = nil

        // If this is an FPWrite command (0x21), we need to handle WriteContinue
        if cmd.isWrite || commandCode == 0x21 {
            // FPWrite payload structure:
            // [0]: Command code (0x21)
            // [1]: Flag
            // [2-3]: ForkRefNum
            // [4-7]: Offset
            // [8-11]: ReqCount (number of bytes to write)

            if afpPayload.count >= 12 {
                let reqCount = Int(afpPayload[8]) << 24 | Int(afpPayload[9]) << 16 |
                               Int(afpPayload[10]) << 8 | Int(afpPayload[11])

                if reqCount > 0 {
                    // Collect write data via WriteContinue
                    writeData = await collectWriteData(
                        source: cmd.source,
                        sequence: cmd.sequence,
                        totalSize: reqCount
                    )
                }
            }
        }

        // Store transaction info for response
        currentTransaction = (cmd.transactionID, cmd.source)

        return AFPIncomingCommand(
            commandCode: commandCode,
            payload: afpPayload,
            writeData: writeData
        )
    }

    // Store current transaction for sendResponse
    private var currentTransaction: (transactionID: UInt16, source: AppleTalkAddress)?

    public func sendResponse(_ response: AFPServerResponse) async throws {
        guard let server = server, let transaction = currentTransaction else {
            throw ASPServerError.noTransaction
        }

        try await server.sendResponse(
            to: transaction.source,
            transactionID: transaction.transactionID,
            errorCode: response.errorCode,
            payload: response.payload
        )

        currentTransaction = nil
    }

    public func requestWriteData(bufferSize: Int) async throws -> Data {
        // This is called if we need more data beyond what WriteContinue already provided
        guard let server = server, let transaction = currentTransaction else {
            throw ASPServerError.noTransaction
        }

        let tid = try await server.sendWriteContinue(
            to: transaction.source,
            sessionID: sessionID,
            sequence: 0,
            bufferSize: bufferSize
        )

        // Wait for response
        return try await withCheckedThrowingContinuation { continuation in
            writeContinueWaiters[tid] = continuation
        }
    }

    public func sendAttention(_ flags: UInt16) async throws {
        // Attention mechanism for server notifications
        // Not implemented in basic version
    }

    public func close() async {
        await markClosed()
    }

    // MARK: - Internal Methods

    func queueCommand(
        transactionID: UInt16,
        sequence: UInt16,
        payload: Data,
        isWrite: Bool,
        source: AppleTalkAddress
    ) {
        let cmd = PendingCommand(
            transactionID: transactionID,
            sequence: sequence,
            payload: payload,
            isWrite: isWrite,
            source: source
        )

        if let continuation = commandContinuation {
            commandContinuation = nil
            continuation.resume(returning: cmd)
        } else {
            pendingCommands.append(cmd)
        }
    }

    func handleWriteContinueResponse(transactionID: UInt16, payload: Data) -> Bool {
        if let continuation = writeContinueWaiters.removeValue(forKey: transactionID) {
            continuation.resume(returning: payload)
            return true
        }
        return false
    }

    func markClosed() {
        isClosed = true
        commandContinuation?.resume(returning: nil)
        commandContinuation = nil
    }

    // MARK: - Write Data Collection

    private func collectWriteData(source: AppleTalkAddress, sequence: UInt16, totalSize: Int) async -> Data {
        guard let server = server else { return Data() }

        var collected = Data()
        let bufferSize = min(totalSize - collected.count, 578)  // ATP max payload

        while collected.count < totalSize {
            let remaining = totalSize - collected.count
            let chunkSize = min(remaining, 578)

            do {
                let tid = try await server.sendWriteContinue(
                    to: source,
                    sessionID: sessionID,
                    sequence: sequence,
                    bufferSize: chunkSize
                )

                // Wait for response with timeout
                let chunk = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                    writeContinueWaiters[tid] = continuation

                    // Timeout after 30 seconds
                    Task {
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                        if let cont = writeContinueWaiters.removeValue(forKey: tid) {
                            cont.resume(throwing: ASPServerError.timeout)
                        }
                    }
                }

                collected.append(chunk)

                if chunk.isEmpty {
                    break  // Client sent no more data
                }
            } catch {
                logger.error("WriteContinue failed: \(error)")
                break
            }
        }

        return collected
    }
}

