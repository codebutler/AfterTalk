import Foundation
import AppleTalkCore
import Logging

struct ASPCommandResponse {
    let resultCode: UInt32
    let payload: Data
}

struct ASPWriteResponse {
    let resultCode: UInt32
    let payload: Data
}

public actor ASPClient {
    private let logger = Logger(label: "com.classicshare.asp")
    private let dispatcher: AppleTalkPacketDispatcher
    private let atpClient: ATPClient
    private let sourceSocket: UInt8
    private let serverSLS: AppleTalkAddress
    private var serverSSS: AppleTalkAddress?
    private var sessionID: UInt8 = 0
    private var sequenceNumber: UInt16 = 0

    // Command serialization: ASP processes one command at a time
    private var commandInFlight = false
    private var commandQueue: [CheckedContinuation<Void, Never>] = []

    // Tickle timer to keep session alive (ASP spec: every 30 seconds)
    private var tickleTask: Task<Void, Never>?

    public init(dispatcher: AppleTalkPacketDispatcher, serverSLS: AppleTalkAddress, sourceSocket: UInt8) {
        self.dispatcher = dispatcher
        self.serverSLS = serverSLS
        self.sourceSocket = sourceSocket
        self.atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: sourceSocket)
    }

    func openSession() async throws {
        logger.debug("openSession: sending to serverSLS \(serverSLS.network).\(serverSLS.node).\(serverSLS.socket)")
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: sourceSocket, version: ASPConstants.version)
        logger.trace("openSession request userBytes: 0x\(String(userBytes, radix: 16)) (func=\(ASPConstants.functionOpen), WSS=\(sourceSocket), ver=0x\(String(ASPConstants.version, radix: 16)))")

        let response = try await atpClient.sendRequest(destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: true)

        // Classic Mac returns: SSS (byte 0), SessionID (byte 1), Error (bytes 2-3)
        let sss = UInt8((response.userBytes >> 24) & 0xFF)
        let sessID = UInt8((response.userBytes >> 16) & 0xFF)
        let error = UInt16(response.userBytes & 0xFFFF)

        logger.trace("openSession RESPONSE raw userBytes: 0x\(String(format: "%08X", response.userBytes))")
        logger.trace("  Parsed: SSS=\(sss) (0x\(String(format: "%02X", sss))), sessionID=\(sessID) (0x\(String(format: "%02X", sessID))), error=\(error)")

        if error != 0 {
            throw AFPError.protocolError("ASP OpenSess failed: \(error)")
        }

        sessionID = sessID
        serverSSS = AppleTalkAddress(network: serverSLS.network, node: serverSLS.node, socket: sss)
        sequenceNumber = 0

        // Tell dispatcher our session ID so background handlers filter correctly
        await dispatcher.setSessionID(sessID)

        // Start tickle timer to keep session alive
        startTickleTimer()

        logger.info("session opened: SSS=\(serverSSS!), sessionID=\(sessionID)")
    }

    func sendTickle() async throws {
        let userBytes = ASPConstants.tickleUserBytes(sessionID: sessionID)
        logger.trace("sendTickle: sessionID=\(sessionID) to SLS \(serverSLS.socket)")
        // Tickle is ALO (at-least-once), not XO - use exactlyOnce: false
        // Don't wait for response - just send
        _ = try await atpClient.sendRequestWithoutWait(destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: false)
    }

    // MARK: - Tickle Timer

    /// Start the tickle timer to keep the ASP session alive.
    /// Per ASP spec: tickle every 30 seconds, session times out after 2 minutes without any packets.
    private func startTickleTimer() {
        tickleTask = Task { [weak self] in
            // Send tickle every 30 seconds to keep session alive
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)  // 30 seconds

                if Task.isCancelled { break }
                guard let self else { break }

                do {
                    try await self.sendTickle()
                    self.logger.debug("Sent ASP tickle")
                } catch {
                    self.logger.warning("ASP tickle failed: \(error)")
                }
            }
        }
    }

    func closeSession() async throws {
        // Stop tickle timer
        tickleTask?.cancel()
        tickleTask = nil

        guard let serverSSS else { return }
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionClose, sessionID: sessionID, sequence: nextSequence())
        _ = try await atpClient.sendRequest(destination: serverSSS, userBytes: userBytes, payload: Data(), exactlyOnce: false)
    }

    public func getStatus() async throws -> Data {
        let userBytes = ASPConstants.getStatusUserBytes()
        let response = try await atpClient.sendRequest(destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: false)
        return response.payload
    }

    func sendCommand(_ commandBlock: Data) async throws -> ASPCommandResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }

        // Serialize commands - ASP processes one at a time
        await acquireCommandSlot()
        defer { releaseCommandSlot() }

        let seq = nextSequence()
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionCommand, sessionID: sessionID, sequence: seq)
        let afpCmdCode = commandBlock.first ?? 0
        logger.debug("sendCommand: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(seq), cmd=0x\(String(format: "%02X", afpCmdCode))")
        logger.trace("  ATP userBytes=0x\(String(format: "%08X", userBytes)) (func=\(ASPConstants.functionCommand), sess=\(sessionID), seq=\(seq))")
        logger.trace("  AFP payload (\(commandBlock.count) bytes): \(commandBlock.prefix(20).map { String(format: "%02X", $0) }.joined(separator: " "))\(commandBlock.count > 20 ? "..." : "")")

        let response = try await atpClient.sendRequest(destination: serverSSS, userBytes: userBytes, payload: commandBlock, exactlyOnce: true)
        logger.debug("command response: resultCode=0x\(String(format: "%08X", response.userBytes)), payload=\(response.payload.count) bytes")
        return ASPCommandResponse(resultCode: response.userBytes, payload: response.payload)
    }

    /// Send an AFP command with write data inline (command + data concatenated).
    /// This is similar to how DSI Write works, avoiding the WriteContinue flow.
    /// For small data (< 566 bytes), this may work better with Personal File Sharing.
    func sendCommandWithInlineData(_ commandBlock: Data, writeData: Data) async throws -> ASPCommandResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }

        // Serialize commands - ASP processes one at a time
        await acquireCommandSlot()
        defer { releaseCommandSlot() }

        let seq = nextSequence()
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionCommand, sessionID: sessionID, sequence: seq)

        // Concatenate command and data like DSI does
        var inlinePayload = Data()
        inlinePayload.append(commandBlock)
        inlinePayload.append(writeData)

        let payloadHex = inlinePayload.prefix(40).map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.debug("sendCommandWithInlineData: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(seq)")
        logger.debug("  payload (\(inlinePayload.count) bytes): \(payloadHex)\(inlinePayload.count > 40 ? "..." : "")")

        let response = try await atpClient.sendRequest(destination: serverSSS, userBytes: userBytes, payload: inlinePayload, exactlyOnce: true)
        logger.debug("inline command response: resultCode=0x\(String(format: "%08X", response.userBytes)), payload=\(response.payload.count) bytes")
        return ASPCommandResponse(resultCode: response.userBytes, payload: response.payload)
    }

    /// Send an AFP command that requires write data (like FPWrite) via ASP Command,
    /// then handle the WriteContinue response to send the actual data.
    /// Mac OS 9 Personal File Sharing doesn't support ASP Write (function 6),
    /// but it does send WriteContinue when it sees FPWrite in an ASP Command.
    func sendCommandWithWriteData(_ commandBlock: Data, writeData: Data) async throws -> ASPWriteResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }

        // Serialize commands - ASP processes one at a time
        await acquireCommandSlot()
        defer { releaseCommandSlot() }

        let sequence = nextSequence()
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionCommand, sessionID: sessionID, sequence: sequence)

        logger.debug("sendCommandWithWriteData: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(sequence)")
        let cmdHex = commandBlock.map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.debug("  commandBlock (\(commandBlock.count) bytes): \(cmdHex)")
        logger.debug("  writeData size: \(writeData.count) bytes")

        // Get WriteContinue stream before sending (event-driven)
        let writeContinueStream = await dispatcher.writeContinueStream(sequence: sequence)
        defer {
            Task { await dispatcher.endWriteCapture(sequence: sequence) }
        }

        // Send command via ASP Command (function 2), not ASP Write (function 6)
        let transactionID = try await atpClient.sendRequestWithoutWait(
            destination: serverSSS,
            userBytes: userBytes,
            payload: commandBlock,  // Just the command, no CBSize prefix
            exactlyOnce: true
        )

        logger.debug("  Waiting for response on TID=0x\(String(format: "%04X", transactionID))")

        // Handle WriteContinue responses via stream (event-driven)
        return try await handleWriteFlow(
            transactionID: transactionID,
            writeData: writeData,
            serverSSS: serverSSS,
            writeContinueStream: writeContinueStream
        )
    }

    /// Send ASP Write (function 6) WITHOUT the CBSize prefix - command block sent directly.
    /// Some servers (like Mac OS 9) may expect this format.
    func sendWriteNoCBSize(_ commandBlock: Data, writeData: Data) async throws -> ASPWriteResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }

        // Serialize commands - ASP processes one at a time
        await acquireCommandSlot()
        defer { releaseCommandSlot() }

        let sequence = nextSequence()
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionWrite, sessionID: sessionID, sequence: sequence)

        logger.debug("sendWriteNoCBSize: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(sequence)")
        let cmdHex = commandBlock.map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.debug("  commandBlock (\(commandBlock.count) bytes): \(cmdHex)")
        logger.debug("  writeData size: \(writeData.count) bytes")

        // Get WriteContinue stream before sending (event-driven)
        let writeContinueStream = await dispatcher.writeContinueStream(sequence: sequence)
        defer {
            Task { await dispatcher.endWriteCapture(sequence: sequence) }
        }

        // Send command directly (no CBSize prefix) via ASP Write (function 6)
        let transactionID = try await atpClient.sendRequestWithoutWait(
            destination: serverSSS,
            userBytes: userBytes,
            payload: commandBlock,  // Command block directly, no size prefix
            exactlyOnce: true
        )

        logger.debug("  Waiting for response on TID=0x\(String(format: "%04X", transactionID))")

        return try await handleWriteFlow(
            transactionID: transactionID,
            writeData: writeData,
            serverSSS: serverSSS,
            writeContinueStream: writeContinueStream
        )
    }

    func sendWrite(_ commandBlock: Data, writeData: Data) async throws -> ASPWriteResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }

        // Serialize commands - ASP processes one at a time
        await acquireCommandSlot()
        defer { releaseCommandSlot() }

        let sequence = nextSequence()
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionWrite, sessionID: sessionID, sequence: sequence)
        let requestPayload = buildWritePayload(commandBlock: commandBlock)

        // Log the exact bytes we're sending
        let cmdHex = commandBlock.map { String(format: "%02X", $0) }.joined(separator: " ")
        let payloadHex = requestPayload.map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.debug("sendWrite: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(sequence)")
        logger.debug("  commandBlock (\(commandBlock.count) bytes): \(cmdHex)")
        logger.debug("  requestPayload (\(requestPayload.count) bytes): \(payloadHex)")
        logger.debug("  writeData size: \(writeData.count) bytes")

        // Get WriteContinue stream before sending (event-driven)
        let writeContinueStream = await dispatcher.writeContinueStream(sequence: sequence)
        defer {
            Task { await dispatcher.endWriteCapture(sequence: sequence) }
        }

        let transactionID = try await atpClient.sendRequestWithoutWait(
            destination: serverSSS,
            userBytes: userBytes,
            payload: requestPayload,
            exactlyOnce: true
        )

        return try await handleWriteFlow(
            transactionID: transactionID,
            writeData: writeData,
            serverSSS: serverSSS,
            writeContinueStream: writeContinueStream
        )
    }

    private func nextSequence() -> UInt16 {
        // Return current value, then increment for next call
        // Mac OS 9 sends seq=0 for the first command, so we must start at 0
        let current = sequenceNumber
        sequenceNumber &+= 1
        // After wrap, skip 0 since 0 should only be used for the first command
        if sequenceNumber == 0 {
            sequenceNumber = 1
        }
        return current
    }

    // MARK: - Command Serialization

    /// Wait for exclusive access to send a command.
    /// ASP processes commands sequentially - only one can be in-flight at a time.
    private func acquireCommandSlot() async {
        if commandInFlight {
            await withCheckedContinuation { continuation in
                commandQueue.append(continuation)
            }
        }
        commandInFlight = true
    }

    /// Release the command slot, allowing the next queued command to proceed.
    private func releaseCommandSlot() {
        if let next = commandQueue.first {
            commandQueue.removeFirst()
            next.resume()
        } else {
            commandInFlight = false
        }
    }
}

enum ASPConstants {
    static let functionClose: UInt8 = 1
    static let functionCommand: UInt8 = 2
    static let functionGetStatus: UInt8 = 3
    static let functionOpen: UInt8 = 4
    static let functionTickle: UInt8 = 5
    static let functionWrite: UInt8 = 6
    static let functionWriteContinue: UInt8 = 7
    static let version: UInt16 = 0x0100

    static func openSessionUserBytes(wssSocket: UInt8, version: UInt16) -> UInt32 {
        UInt32(functionOpen) << 24 | UInt32(wssSocket) << 16 | UInt32(version)
    }

    static func commandUserBytes(function: UInt8, sessionID: UInt8, sequence: UInt16) -> UInt32 {
        UInt32(function) << 24 | UInt32(sessionID) << 16 | UInt32(sequence)
    }

    static func getStatusUserBytes() -> UInt32 {
        UInt32(functionGetStatus) << 24
    }

    static func tickleUserBytes(sessionID: UInt8) -> UInt32 {
        // Tickle format: function (1) + sessionID (1) + unused (2)
        UInt32(functionTickle) << 24 | UInt32(sessionID) << 16
    }
}

private extension ASPClient {
    func buildWritePayload(commandBlock: Data) -> Data {
        var payload = Data()
        payload.append(UInt8((commandBlock.count >> 8) & 0xFF))
        payload.append(UInt8(commandBlock.count & 0xFF))
        payload.append(commandBlock)
        return payload
    }

    func handleWriteFlow(
        transactionID: UInt16,
        writeData: Data,
        serverSSS: AppleTalkAddress,
        writeContinueStream: AsyncStream<WriteContinueRequest>
    ) async throws -> ASPWriteResponse {
        // Use actor-isolated state for offset tracking
        actor WriteState {
            var offset = 0
            func advance(by amount: Int) { offset += amount }
            func currentOffset() -> Int { offset }
        }
        let state = WriteState()

        // Use TaskGroup to concurrently handle WriteContinue requests and wait for final response
        return try await withThrowingTaskGroup(of: ASPWriteResponse?.self) { group in
            // Task 1: Handle WriteContinue requests from the stream
            group.addTask {
                for await request in writeContinueStream {
                    let currentOffset = await state.currentOffset()
                    let available = request.bufferSize
                    let end = min(writeData.count, currentOffset + available)
                    let chunk = writeData.subdata(in: currentOffset..<end)
                    await state.advance(by: chunk.count)
                    let newOffset = await state.currentOffset()

                    self.logger.trace("Write: Responding to WriteContinue TID=0x\(String(format: "%04X", request.transactionID)) with \(chunk.count) bytes (offset now \(newOffset))")

                    // Standard TResp with EOM for single-packet response
                    try await self.atpClient.sendResponse(
                        destination: request.destination,
                        transactionID: request.transactionID,
                        userBytes: 0,
                        payload: chunk,
                        endOfMessage: true
                    )
                }
                // Stream ended without getting final response
                return nil
            }

            // Task 2: Wait for final response (with 4 second timeout)
            group.addTask {
                guard let response = await self.dispatcher.waitForResponse(transactionID: transactionID, timeoutSeconds: 4.0) else {
                    return nil
                }
                self.logger.debug("Write: Got final response resultCode=0x\(String(format: "%08X", response.userBytes))")
                // Send TRel to release the XO transaction
                try? await self.atpClient.sendTRel(destination: serverSSS, transactionID: transactionID)
                return ASPWriteResponse(resultCode: response.userBytes, payload: response.payload)
            }

            // Wait for the first non-nil result (the final response)
            for try await result in group {
                if let response = result {
                    group.cancelAll()
                    return response
                }
            }

            throw AFPError.protocolError("ASP Write timeout.")
        }
    }
}
