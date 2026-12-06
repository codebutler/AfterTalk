import Foundation
import AppleTalkCore
import Logging
import Utilities

struct ASPCommandResponse {
    let resultCode: UInt32
    let payload: Data
}

struct ASPWriteResponse {
    let resultCode: UInt32
    let payload: Data
}

public actor ASPClient {
    private let logger = Logger(label: "com.codebutler.aftertalk.asp")
    private let dispatcher: AppleTalkPacketDispatcher
    private let atpClient: ATPClient
    private let sourceSocket: UInt8
    private let serverSLS: AppleTalkAddress
    private var serverSSS: AppleTalkAddress?
    private var sessionID: UInt8 = 0
    private var sequenceCounter = ASPSequenceCounter()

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

    deinit {
        tickleTask?.cancel()
    }

    func openSession() async throws {
        logger.debug("openSession: sending to serverSLS \(serverSLS.network).\(serverSLS.node).\(serverSLS.socket)")
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.openSessionUserBytes(wssSocket: sourceSocket)
        logger.trace("openSession request userBytes: 0x\(String(userBytes, radix: 16)) (func=\(ASPPacketBuilder.FunctionCode.openSession.rawValue), WSS=\(sourceSocket), ver=0x\(String(ASPPacketBuilder.version, radix: 16)))")

        let response = try await atpClient.sendRequest(destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: true)

        // Use ASPResponseParser for response parsing (no code duplication)
        let parsed = ASPResponseParser.parseOpenSessionResponse(response.userBytes)

        logger.trace("openSession RESPONSE raw userBytes: 0x\(String(format: "%08X", response.userBytes))")
        logger.trace("  Parsed: SSS=\(parsed.sss) (0x\(String(format: "%02X", parsed.sss))), sessionID=\(parsed.sessionID) (0x\(String(format: "%02X", parsed.sessionID))), error=\(parsed.error)")

        if !parsed.isSuccess {
            throw AFPError.protocolError("ASP OpenSess failed: \(parsed.error)")
        }

        sessionID = parsed.sessionID
        serverSSS = AppleTalkAddress(network: serverSLS.network, node: serverSLS.node, socket: parsed.sss)
        sequenceCounter.reset()

        // Tell dispatcher our session ID so background handlers filter correctly
        await dispatcher.setSessionID(parsed.sessionID)

        // Start tickle timer to keep session alive
        startTickleTimer()

        logger.info("session opened: SSS=\(serverSSS!), sessionID=\(sessionID)")
    }

    func sendTickle() async throws {
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.tickleUserBytes(sessionID: sessionID)
        logger.trace("sendTickle: sessionID=\(sessionID) to SLS \(serverSLS.socket)")
        // Tickle is ALO (at-least-once), not XO - use exactlyOnce: false
        // Don't wait for response - just send
        _ = try await atpClient.sendRequestWithoutWait(destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: false)
    }

    // MARK: - Tickle Timer

    /// Start the tickle timer to keep the ASP session alive.
    /// Per ASP spec: tickle every 30 seconds, session times out after 2 minutes without any packets.
    private func startTickleTimer() {
        tickleTask?.cancel()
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

        guard let sss = serverSSS else { return }
        serverSSS = nil
        // Per Inside AppleTalk Ch. 11: ASP CloseSession uses sequence number 0 (not command sequence)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .closeSession, sessionID: sessionID, sequence: 0)
        _ = try await atpClient.sendRequest(destination: sss, userBytes: userBytes, payload: Data(), exactlyOnce: false)
    }

    public func getStatus() async throws -> Data {
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.getStatusUserBytes()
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

        let seq = sequenceCounter.next()
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .command, sessionID: sessionID, sequence: seq)
        let afpCmdCode = commandBlock.first ?? 0
        logger.debug("sendCommand: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(seq), cmd=0x\(String(format: "%02X", afpCmdCode))")
        logger.trace("  ATP userBytes=0x\(String(format: "%08X", userBytes)) (func=\(ASPPacketBuilder.FunctionCode.command.rawValue), sess=\(sessionID), seq=\(seq))")
        logger.trace("  AFP payload (\(commandBlock.count) bytes): \(commandBlock.hexString(maxBytes: 20))")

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

        let seq = sequenceCounter.next()
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .command, sessionID: sessionID, sequence: seq)

        // Use ASPPacketBuilder for inline payload construction (no code duplication)
        let inlinePayload = ASPPacketBuilder.inlinePayload(commandBlock: commandBlock, writeData: writeData)

        logger.debug("sendCommandWithInlineData: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(seq)")
        logger.debug("  payload (\(inlinePayload.count) bytes): \(inlinePayload.hexString(maxBytes: 40))")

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

        let sequence = sequenceCounter.next()
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .command, sessionID: sessionID, sequence: sequence)

        logger.debug("sendCommandWithWriteData: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(sequence)")
        logger.debug("  commandBlock (\(commandBlock.count) bytes): \(commandBlock.hexString())")
        logger.debug("  writeData size: \(writeData.count) bytes")

        // Get WriteContinue stream before sending (event-driven)
        let writeContinueStream = await dispatcher.writeContinueStream(sequence: sequence)

        do {
            // Send command via ASP Command (function 2), not ASP Write (function 6)
            let transactionID = try await atpClient.sendRequestWithoutWait(
                destination: serverSSS,
                userBytes: userBytes,
                payload: commandBlock,  // Just the command, no CBSize prefix
                exactlyOnce: true
            )

            logger.debug("  Waiting for response on TID=0x\(String(format: "%04X", transactionID))")

            let result = try await handleWriteFlow(
                transactionID: transactionID,
                writeData: writeData,
                serverSSS: serverSSS,
                writeContinueStream: writeContinueStream
            )
            await dispatcher.endWriteCapture(sequence: sequence)
            return result
        } catch {
            await dispatcher.endWriteCapture(sequence: sequence)
            throw error
        }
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

        let sequence = sequenceCounter.next()
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .write, sessionID: sessionID, sequence: sequence)

        logger.debug("sendWriteNoCBSize: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(sequence)")
        logger.debug("  commandBlock (\(commandBlock.count) bytes): \(commandBlock.hexString())")
        logger.debug("  writeData size: \(writeData.count) bytes")

        // Get WriteContinue stream before sending (event-driven)
        let writeContinueStream = await dispatcher.writeContinueStream(sequence: sequence)

        do {
            // Send command directly (no CBSize prefix) via ASP Write (function 6)
            let transactionID = try await atpClient.sendRequestWithoutWait(
                destination: serverSSS,
                userBytes: userBytes,
                payload: commandBlock,  // Command block directly, no size prefix
                exactlyOnce: true
            )

            logger.debug("  Waiting for response on TID=0x\(String(format: "%04X", transactionID))")

            let result = try await handleWriteFlow(
                transactionID: transactionID,
                writeData: writeData,
                serverSSS: serverSSS,
                writeContinueStream: writeContinueStream
            )
            await dispatcher.endWriteCapture(sequence: sequence)
            return result
        } catch {
            await dispatcher.endWriteCapture(sequence: sequence)
            throw error
        }
    }

    func sendWrite(_ commandBlock: Data, writeData: Data) async throws -> ASPWriteResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }

        // Serialize commands - ASP processes one at a time
        await acquireCommandSlot()
        defer { releaseCommandSlot() }

        let sequence = sequenceCounter.next()
        // Use ASPPacketBuilder for user bytes and payload construction (no code duplication)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .write, sessionID: sessionID, sequence: sequence)
        let requestPayload = ASPPacketBuilder.writePayload(commandBlock: commandBlock)

        // Log the exact bytes we're sending
        logger.debug("sendWrite: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(sequence)")
        logger.debug("  commandBlock (\(commandBlock.count) bytes): \(commandBlock.hexString())")
        logger.debug("  requestPayload (\(requestPayload.count) bytes): \(requestPayload.hexString())")
        logger.debug("  writeData size: \(writeData.count) bytes")

        // Get WriteContinue stream before sending (event-driven)
        let writeContinueStream = await dispatcher.writeContinueStream(sequence: sequence)

        do {
            let transactionID = try await atpClient.sendRequestWithoutWait(
                destination: serverSSS,
                userBytes: userBytes,
                payload: requestPayload,
                exactlyOnce: true
            )

            let result = try await handleWriteFlow(
                transactionID: transactionID,
                writeData: writeData,
                serverSSS: serverSSS,
                writeContinueStream: writeContinueStream
            )
            await dispatcher.endWriteCapture(sequence: sequence)
            return result
        } catch {
            await dispatcher.endWriteCapture(sequence: sequence)
            throw error
        }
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

// MARK: - Write Flow Handling

private extension ASPClient {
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
        let dataSize = writeData.count

        enum WriteFlowEvent: Sendable {
            case finalResponse(ASPWriteResponse)
            case timedOut
            case streamEnded
        }

        // Use TaskGroup to concurrently handle WriteContinue requests and wait for final response
        return try await withThrowingTaskGroup(of: WriteFlowEvent.self) { group in
            // Task 1: Handle WriteContinue requests from the stream
            group.addTask {
                for await request in writeContinueStream {
                    // Cap single ATP WriteContinue response to max 8 packets * 578 bytes (4624 bytes)
                    let maxATPResponseBytes = ATPPacketBuilder.maxUserData * 8
                    let effectiveRequestedSize = min(request.bufferSize, maxATPResponseBytes)

                    guard let chunkResult = ASPWriteChunkCalculator.calculateChunk(
                        dataSize: dataSize,
                        currentOffset: await state.currentOffset(),
                        requestedBufferSize: effectiveRequestedSize
                    ) else {
                        // No more data to send
                        continue
                    }

                    let base = writeData.startIndex
                    let chunk = Data(writeData[(base + chunkResult.range.lowerBound)..<(base + chunkResult.range.upperBound)])
                    await state.advance(by: chunkResult.chunkSize)
                    let newOffset = await state.currentOffset()

                    self.logger.trace("Write: Responding to WriteContinue TID=0x\(String(format: "%04X", request.transactionID)) with \(chunkResult.chunkSize) bytes (offset now \(newOffset))")

                    // Segment chunk across sequenced ATP TResp packets (max 578 bytes each, seq 0..7)
                    let maxPacketPayload = ATPPacketBuilder.maxUserData
                    var sentOffset = 0
                    var seq: UInt8 = 0
                    repeat {
                        let remaining = chunk.count - sentOffset
                        let packetLen = min(remaining, maxPacketPayload)
                        let packetEnd = sentOffset + packetLen
                        let isLast = (packetEnd >= chunk.count) || (seq == 7)
                        let slice = Data(chunk[(chunk.startIndex + sentOffset)..<(chunk.startIndex + packetEnd)])

                        try await self.atpClient.sendResponse(
                            destination: request.destination,
                            transactionID: request.transactionID,
                            sequenceNumber: seq,
                            userBytes: 0,
                            payload: slice,
                            endOfMessage: isLast
                        )
                        sentOffset = packetEnd
                        seq &+= 1
                    } while sentOffset < chunk.count && seq < 8
                }
                return .streamEnded
            }

            // Task 2: Wait for final response (with 4 second timeout)
            group.addTask {
                guard let response = await self.dispatcher.waitForResponse(transactionID: transactionID, timeoutSeconds: 4.0) else {
                    return .timedOut
                }
                self.logger.debug("Write: Got final response resultCode=0x\(String(format: "%08X", response.userBytes))")
                // Send TRel to release the XO transaction
                try? await self.atpClient.sendTRel(destination: serverSSS, transactionID: transactionID)
                return .finalResponse(ASPWriteResponse(resultCode: response.userBytes, payload: response.payload))
            }

            // Cancel the other task immediately as soon as we get a final response OR a timeout (no deadlock!)
            for try await event in group {
                switch event {
                case .finalResponse(let response):
                    group.cancelAll()
                    return response
                case .timedOut:
                    group.cancelAll()
                    throw AFPError.protocolError("ASP Write timeout.")
                case .streamEnded:
                    // Continue waiting for final response (or timeout) from Task 2
                    continue
                }
            }

            throw AFPError.protocolError("ASP Write timeout.")
        }
    }
}
