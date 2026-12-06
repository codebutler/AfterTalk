#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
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

/// ASP session maintenance (Inside AppleTalk ch. 11): each end tickles the
/// other every `tickleInterval`, and an end that hears nothing on the session
/// for `maintenanceTimeout` considers it dead.
public struct ASPSessionTiming: Sendable {
    public var tickleInterval: Duration
    public var maintenanceTimeout: Duration

    public init(tickleInterval: Duration = .seconds(30), maintenanceTimeout: Duration = .seconds(120)) {
        self.tickleInterval = tickleInterval
        self.maintenanceTimeout = maintenanceTimeout
    }

    public static let standard = ASPSessionTiming()
}

/// Why an open ASP session ended without the client closing it.
public enum ASPSessionLoss: Sendable, Equatable {
    /// The server sent CloseSess.
    case closedByServer
    /// Nothing arrived from the server for the maintenance timeout.
    case timedOut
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

    private let timing: ASPSessionTiming
    private var lossHandler: (@Sendable (ASPSessionLoss) -> Void)?

    public init(
        dispatcher: AppleTalkPacketDispatcher, serverSLS: AppleTalkAddress, sourceSocket: UInt8,
        timing: ASPSessionTiming = .standard
    ) {
        self.timing = timing
        self.dispatcher = dispatcher
        self.serverSLS = serverSLS
        self.sourceSocket = sourceSocket
        self.atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: sourceSocket)
    }

    /// How long an OpenSess we gave up on is still listened for: a reply
    /// arriving then opened a session on the server, which we close.
    static let lateOpenSessionWindow: Duration = .seconds(10)

    func openSession(retryPolicy: ATPRetryPolicy = .default) async throws {
        logger.debug("openSession: sending to serverSLS \(serverSLS.network).\(serverSLS.node).\(serverSLS.socket)")
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.openSessionUserBytes(wssSocket: sourceSocket)
        logger.trace("openSession request userBytes: 0x\(String(userBytes, radix: 16)) (func=\(ASPPacketBuilder.FunctionCode.openSession.rawValue), WSS=\(sourceSocket), ver=0x\(String(ASPPacketBuilder.version, radix: 16)))")

        // ATP-XO with one response packet: the OpenSessReply (Inside
        // AppleTalk 11-27). A server answering a one-packet request sends
        // no EOM, so the request must ask for exactly one.
        let response = try await atpClient.sendRequest(
            destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: true,
            bitmap: ATPPacketBuilder.bitmapSingle, retryPolicy: retryPolicy,
            lateResponseWindow: Self.lateOpenSessionWindow,
            onLateResponse: { [weak self] late in await self?.closeLateSession(late) }
        )

        // Use ASPResponseParser for response parsing (no code duplication)
        let parsed = ASPResponseParser.parseOpenSessionResponse(response.userBytes)

        logger.trace("openSession RESPONSE raw userBytes: 0x\(response.userBytes.hex(8))")
        logger.trace("  Parsed: SSS=\(parsed.sss) (0x\(parsed.sss.hex(2))), sessionID=\(parsed.sessionID) (0x\(parsed.sessionID.hex(2))), error=\(parsed.error)")

        if !parsed.isSuccess {
            throw AFPError.protocolError("ASP OpenSess failed: \(parsed.error)")
        }

        sessionID = parsed.sessionID
        serverSSS = AppleTalkAddress(network: serverSLS.network, node: serverSLS.node, socket: parsed.sss)
        sequenceCounter.reset()

        // Tell dispatcher our session ID and the SSS so background handlers
        // accept session requests only from the server that owns the session.
        await dispatcher.setSessionID(parsed.sessionID)
        await dispatcher.setServerSessionSocket(serverSSS!)

        // Start tickle timer to keep session alive
        startTickleTimer()

        logger.info("session opened: SSS=\(serverSSS!), sessionID=\(sessionID)")
    }

    /// An OpenSessReply arrived after we gave up: the server opened a
    /// session nobody will use. Close it from this socket (its WSS).
    private func closeLateSession(_ response: ATPResponse) async {
        let parsed = ASPResponseParser.parseOpenSessionResponse(response.userBytes)
        // Not the session we hold (a later OpenSess may have opened one).
        guard parsed.isSuccess, !(serverSSS?.socket == parsed.sss && sessionID == parsed.sessionID) else { return }
        let sss = AppleTalkAddress(network: serverSLS.network, node: serverSLS.node, socket: parsed.sss)
        logger.info("late OpenSessReply: closing session \(parsed.sessionID) at \(sss)")
        let userBytes = ASPPacketBuilder.closeSessionUserBytes(sessionID: parsed.sessionID)
        _ = try? await atpClient.sendRequest(
            destination: sss, userBytes: userBytes, payload: Data(), exactlyOnce: false,
            bitmap: ATPPacketBuilder.bitmapSingle, retryPolicy: .fast
        )
    }

    /// Wait (bounded) until an abandoned OpenSess can no longer be answered
    /// and the CloseSess for any late reply is done: the dispatcher counts
    /// a late reply's handler as outstanding until it returns.
    func settleAbandonedOpenSession() async {
        let deadline = ContinuousClock.now + Self.lateOpenSessionWindow + .seconds(10)
        while ContinuousClock.now < deadline, await dispatcher.hasAbandonedTransactions {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func sendTickle() async throws {
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.tickleUserBytes(sessionID: sessionID)
        logger.trace("sendTickle: sessionID=\(sessionID) to SLS \(serverSLS.socket)")
        // Tickle is ALO (at-least-once), not XO; no response is expected
        // and none is waited for (Inside AppleTalk 11-35). One packet asked
        // for: an empty bitmap is not a valid request.
        _ = try await atpClient.sendRequestWithoutWait(
            destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: false,
            bitmap: ATPPacketBuilder.bitmapSingle, expectsResponse: false
        )
    }

    // MARK: - Tickle Timer

    /// Start the tickle timer to keep the ASP session alive.
    /// Per ASP spec: tickle every 30 seconds, session times out after 2 minutes without any packets.
    private func startTickleTimer() {
        let timing = self.timing
        tickleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timing.tickleInterval)
                if Task.isCancelled { break }
                guard let self else { break }
                // Session maintenance: checked on the tickle beat rather than
                // with a timer restarted per packet.
                let silent = ContinuousClock.now - (await self.dispatcher.lastHeardFromServer)
                if silent > timing.maintenanceTimeout {
                    self.logger.warning("ASP session timed out: nothing from the server for \(silent)")
                    await self.reportLoss(.timedOut)
                    break
                }
                do {
                    try await self.sendTickle()
                    self.logger.debug("Sent ASP tickle")
                } catch {
                    self.logger.warning("ASP tickle failed: \(error)")
                }
            }
        }
    }

    /// Called once when the session ends without the client closing it.
    public func onLoss(_ handler: @escaping @Sendable (ASPSessionLoss) -> Void) {
        lossHandler = handler
    }

    func reportLoss(_ loss: ASPSessionLoss) {
        tickleTask?.cancel()
        tickleTask = nil
        let handler = lossHandler
        lossHandler = nil
        handler?(loss)
    }

    /// Stop tickling without telling the server (the session is gone).
    func abandon() {
        tickleTask?.cancel()
        tickleTask = nil
        lossHandler = nil
    }

    func closeSession() async throws {
        // Stop tickle timer
        tickleTask?.cancel()
        tickleTask = nil
        lossHandler = nil

        guard let serverSSS else { return }
        // ATP-ALO, one response packet: the CloseSessReply (11-36).
        let userBytes = ASPPacketBuilder.closeSessionUserBytes(sessionID: sessionID)
        _ = try await atpClient.sendRequest(
            destination: serverSSS, userBytes: userBytes, payload: Data(), exactlyOnce: false, bitmap: ATPPacketBuilder.bitmapSingle
        )
    }

    /// CloseSess sent once, not waited for (a station going away).
    func closeSessionNow() async {
        tickleTask?.cancel()
        tickleTask = nil
        lossHandler = nil
        guard let serverSSS else { return }
        let userBytes = ASPPacketBuilder.closeSessionUserBytes(sessionID: sessionID)
        _ = try? await atpClient.sendRequestWithoutWait(
            destination: serverSSS, userBytes: userBytes, payload: Data(), exactlyOnce: false,
            bitmap: ATPPacketBuilder.bitmapSingle, expectsResponse: false
        )
    }

    public func getStatus() async throws -> Data {
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.getStatusUserBytes()
        // ATP-ALO, up to eight GetStatusReply packets (11-29).
        let response = try await atpClient.sendRequest(
            destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: false, bitmap: ATPPacketBuilder.bitmapAll
        )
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
        logger.debug("sendCommand: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(seq), cmd=0x\(afpCmdCode.hex(2))")
        logger.trace("  ATP userBytes=0x\(userBytes.hex(8)) (func=\(ASPPacketBuilder.FunctionCode.command.rawValue), sess=\(sessionID), seq=\(seq))")
        // Never the bytes: FPLogin, FPLoginCont, FPOpenVol and
        // FPChangePassword carry passwords or values derived from them.
        logger.trace("  AFP command block: \(commandBlock.count) bytes")

        let response = try await atpClient.sendRequest(destination: serverSSS, userBytes: userBytes, payload: commandBlock, exactlyOnce: true)
        logger.debug("command response: resultCode=0x\(response.userBytes.hex(8)), payload=\(response.payload.count) bytes")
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
        logger.debug("  payload: \(inlinePayload.count) bytes")

        let response = try await atpClient.sendRequest(destination: serverSSS, userBytes: userBytes, payload: inlinePayload, exactlyOnce: true)
        logger.debug("inline command response: resultCode=0x\(response.userBytes.hex(8)), payload=\(response.payload.count) bytes")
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
        logger.debug("  commandBlock: \(commandBlock.count) bytes")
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

        logger.debug("  Waiting for response on TID=0x\(transactionID.hex(4))")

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

        let sequence = sequenceCounter.next()
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .write, sessionID: sessionID, sequence: sequence)

        logger.debug("sendWriteNoCBSize: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(sequence)")
        logger.debug("  commandBlock: \(commandBlock.count) bytes")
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

        logger.debug("  Waiting for response on TID=0x\(transactionID.hex(4))")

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

        let sequence = sequenceCounter.next()
        // Use ASPPacketBuilder for user bytes and payload construction (no code duplication)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .write, sessionID: sessionID, sequence: sequence)
        let requestPayload = ASPPacketBuilder.writePayload(commandBlock: commandBlock)

        // Log the exact bytes we're sending
        logger.debug("sendWrite: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(sequence)")
        logger.debug("  commandBlock: \(commandBlock.count) bytes")
        logger.debug("  requestPayload: \(requestPayload.count) bytes")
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

        // Use TaskGroup to concurrently handle WriteContinue requests and wait for final response
        return try await withThrowingTaskGroup(of: ASPWriteResponse?.self) { group in
            // Task 1: Handle WriteContinue requests from the stream
            group.addTask {
                for await request in writeContinueStream {
                    // Use ASPWriteChunkCalculator for pure chunk calculation (no code duplication)
                    // WriteContinueReply data rides in ATP response packets of
                    // at most 578 bytes each (Inside AppleTalk 11-34), and only
                    // as many packets as the request's bitmap asks for.
                    let packetsAllowed = max(1, (~request.bitmap).trailingZeroBitCount)
                    let replyLimit = min(request.bufferSize, packetsAllowed * ATPPacketBuilder.maxUserData)
                    guard let chunkResult = ASPWriteChunkCalculator.calculateChunk(
                        dataSize: dataSize,
                        currentOffset: await state.currentOffset(),
                        requestedBufferSize: replyLimit
                    ) else {
                        // No more data to send
                        continue
                    }

                    let chunk = writeData.subdata(in: chunkResult.range)
                    await state.advance(by: chunkResult.chunkSize)
                    let newOffset = await state.currentOffset()

                    self.logger.trace("Write: Responding to WriteContinue TID=0x\(request.transactionID.hex(4)) with \(chunkResult.chunkSize) bytes (offset now \(newOffset))")

                    try await self.atpClient.sendResponsePackets(
                        destination: request.destination,
                        transactionID: request.transactionID,
                        userBytes: 0,
                        payload: chunk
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
                self.logger.debug("Write: Got final response resultCode=0x\(response.userBytes.hex(8))")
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

            // No final response to the FPWrite (or the dispatcher stopped).
            await self.dispatcher.endTransaction(transactionID)
            throw ATPResponseTimeout(attempts: 1)
        }
    }
}
