#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore
import Logging
import Utilities

/// Result code and reply data of an ASP `SPCommand` (*Inside AppleTalk, 2nd Ed.*, Ch. 11).
struct ASPCommandResponse {
    let resultCode: UInt32
    let payload: Data
}

/// Result code and reply data of an ASP `SPWrite` (*Inside AppleTalk, 2nd Ed.*, Ch. 11).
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

/// Workstation side of the AppleTalk Session Protocol: opens a session, sends commands and writes, and
/// answers tickles and attentions (*Inside AppleTalk, 2nd Ed.*, Ch. 11).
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
    private var sessionGeneration: UInt64 = 0
    /// Whether the session is over. Command and Write retry without end while it lives (Inside AppleTalk, 2nd Ed.,
    /// Ch. 11): a server may need a minute to spin up a disc. The session maintenance timer ends them when the
    /// server is gone.
    private var sessionEnded = false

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
        sessionGeneration &+= 1
        let gen = sessionGeneration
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

        guard sessionGeneration == gen else {
            let sss = AppleTalkAddress(network: serverSLS.network, node: serverSLS.node, socket: parsed.sss)
            let closeBytes = ASPPacketBuilder.closeSessionUserBytes(sessionID: parsed.sessionID)
            _ = try? await atpClient.sendRequestWithoutWait(
                destination: sss, userBytes: closeBytes, payload: Data(), exactlyOnce: false,
                bitmap: ATPPacketBuilder.bitmapSingle, expectsResponse: false
            )
            throw CancellationError()
        }

        let openedSSS = AppleTalkAddress(network: serverSLS.network, node: serverSLS.node, socket: parsed.sss)
        sessionID = parsed.sessionID
        serverSSS = openedSSS
        sequenceCounter.reset()
        sessionEnded = false

        // Tell dispatcher our session ID and the SSS so background handlers
        // accept session requests only from the server that owns the session.
        await dispatcher.setSessionID(parsed.sessionID)
        await dispatcher.setServerSessionSocket(openedSSS)

        guard sessionGeneration == gen else {
            throw CancellationError()
        }

        // Start tickle timer to keep session alive
        startTickleTimer()

        logger.info("session opened: SSS=\(openedSSS), sessionID=\(sessionID)")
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

    /// Send an outbound ASP `SPTickle` (function `5`) to the server's SLS.
    ///
    /// Per *Inside AppleTalk, Second Edition*, Chapter 11 ("Session Maintenance", p. 11-35,
    /// Fig. 11-14) and verified against Classic Mac OS System 7.6.1 `.XPP` (`DRVR:40`,
    /// `0x488..0x4b4`), `SPTickle` is sent as an ATP At-Least-Once (`ALO`, `XO = 0`) request
    /// with **`bitmap = 0x00`** (`numOfBuffs = 0`), expecting no `TResp`.
    func sendTickle() async throws {
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.tickleUserBytes(sessionID: sessionID)
        logger.trace("sendTickle: sessionID=\(sessionID) to SLS \(serverSLS.socket)")
        // System 7.6.1 .XPP (DRVR:40, 0x488..0x4b4): NSendRequest with atpFlags=0x00 (ALO)
        // and bitmap=0x00 (numOfBuffs=0); no TResp is expected (Inside AppleTalk Ch. 11 p. 11-35).
        _ = try await atpClient.sendRequestWithoutWait(
            destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: false,
            bitmap: ATPPacketBuilder.bitmapNone, expectsResponse: false
        )
    }

    // MARK: - Tickle Timer

    /// Start the tickle timer to keep the ASP session alive.
    /// Per ASP spec: tickle every 30 seconds, session times out after 2 minutes without any packets.
    private func startTickleTimer() {
        tickleTask?.cancel()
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

    /// Ends the commands that wait for a reply, at their next retry, and refuses new ones.
    func markSessionEnded() {
        sessionEnded = true
    }

    private func isSessionOpen() -> Bool { !sessionEnded }

    func reportLoss(_ loss: ASPSessionLoss) {
        sessionEnded = true
        tickleTask?.cancel()
        tickleTask = nil
        let handler = lossHandler
        lossHandler = nil
        handler?(loss)
    }

    /// Stop tickling without telling the server (the session is gone).
    func abandon() {
        sessionEnded = true
        sessionGeneration &+= 1
        tickleTask?.cancel()
        tickleTask = nil
        lossHandler = nil
    }

    func closeSession() async throws {
        sessionGeneration &+= 1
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
        sessionGeneration &+= 1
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
        guard !sessionEnded else { throw AFPError.notConnected }

        let seq = sequenceCounter.next()
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .command, sessionID: sessionID, sequence: seq)
        let afpCmdCode = commandBlock.first ?? 0
        logger.debug("sendCommand: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(seq), cmd=0x\(afpCmdCode.hex(2))")
        logger.trace("  ATP userBytes=0x\(userBytes.hex(8)) (func=\(ASPPacketBuilder.FunctionCode.command.rawValue), sess=\(sessionID), seq=\(seq))")
        // Never the bytes: FPLogin, FPLoginCont, FPOpenVol and
        // FPChangePassword carry passwords or values derived from them.
        logger.trace("  AFP command block: \(commandBlock.count) bytes")

        let response = try await atpClient.sendRequest(
            destination: serverSSS, userBytes: userBytes, payload: commandBlock, exactlyOnce: true,
            retryPolicy: .unlimited, isStillWanted: { [weak self] in await self?.isSessionOpen() ?? false }
        )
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
        guard !sessionEnded else { throw AFPError.notConnected }

        let seq = sequenceCounter.next()
        // Use ASPPacketBuilder for user bytes construction (no code duplication)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .command, sessionID: sessionID, sequence: seq)

        // Use ASPPacketBuilder for inline payload construction (no code duplication)
        let inlinePayload = ASPPacketBuilder.inlinePayload(commandBlock: commandBlock, writeData: writeData)

        logger.debug("sendCommandWithInlineData: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(seq)")
        logger.debug("  payload: \(inlinePayload.count) bytes")

        let response = try await atpClient.sendRequest(
            destination: serverSSS, userBytes: userBytes, payload: inlinePayload, exactlyOnce: true,
            retryPolicy: .unlimited, isStillWanted: { [weak self] in await self?.isSessionOpen() ?? false }
        )
        logger.debug("inline command response: resultCode=0x\(response.userBytes.hex(8)), payload=\(response.payload.count) bytes")
        return ASPCommandResponse(resultCode: response.userBytes, payload: response.payload)
    }

    /// Send an AFP command that requires write data (like `FPWrite`) via ASP `SPCommand`
    /// (function `2`), then handle the `SPWriteContinue` flow to stream the write data.
    ///
    /// Mac OS 9 Personal File Sharing accepts `FPWrite` over ASP `SPCommand` (function `2`)
    /// and responds with `SPWriteContinue`. Initial `TReq` retries follow `retryPolicy` using
    /// a single XO transaction ID per *Inside AppleTalk, Second Edition*, Ch. 9 (pp. 9-22–9-23)
    /// and System 7.6.1 `.XPP` (`DRVR:40`, `0x724`).
    func sendCommandWithWriteData(
        _ commandBlock: Data,
        writeData: Data,
        retryPolicy: ATPRetryPolicy = .unlimited
    ) async throws -> ASPWriteResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }

        // Serialize commands - ASP processes one at a time
        await acquireCommandSlot()
        defer { releaseCommandSlot() }
        guard !sessionEnded else { throw AFPError.notConnected }

        // A cancelled caller sends nothing new and takes no sequence number, because a server may refuse a
        // command after a gap. From here on the write is finished (``finishWrite(_:)``).
        try Task.checkCancellation()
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

        // Handle initial TReq (with ATP retries) and WriteContinue responses via stream
        return try await finishWrite(
            userBytes: userBytes,
            requestPayload: commandBlock,
            writeData: writeData,
            serverSSS: serverSSS,
            writeContinueStream: writeContinueStream,
            retryPolicy: retryPolicy
        )
    }

    /// Send an ASP `SPWrite` (function `6`) request with raw `commandBlock` (no 2-byte `CBSize`
    /// prefix) and ATP `TReq` retries per *Inside AppleTalk, Second Edition*, Chapter 11
    /// (pp. 11-32–11-34, Fig. 11-12) and System 7.6.1 `.XPP` (`DRVR:40`, `0x6d2..0x744`, `0x724`).
    func sendWrite(
        _ commandBlock: Data,
        writeData: Data,
        retryPolicy: ATPRetryPolicy = .unlimited
    ) async throws -> ASPWriteResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }

        // Serialize commands - ASP processes one at a time
        await acquireCommandSlot()
        defer { releaseCommandSlot() }
        guard !sessionEnded else { throw AFPError.notConnected }

        // A cancelled caller sends nothing new and takes no sequence number, because a server may refuse a
        // command after a gap. From here on the write is finished (``finishWrite(_:)``).
        try Task.checkCancellation()
        let sequence = sequenceCounter.next()
        // Use ASPPacketBuilder for user bytes and raw command block payload (no 2-byte CBSize prefix)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .write, sessionID: sessionID, sequence: sequence)
        let requestPayload = ASPPacketBuilder.writePayload(commandBlock: commandBlock)

        // Log the exact lengths we're sending
        logger.debug("sendWrite: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(sequence)")
        logger.debug("  commandBlock: \(commandBlock.count) bytes")
        logger.debug("  requestPayload: \(requestPayload.count) bytes")
        logger.debug("  writeData size: \(writeData.count) bytes")

        // Get WriteContinue stream before sending (event-driven)
        let writeContinueStream = await dispatcher.writeContinueStream(sequence: sequence)
        defer {
            Task { await dispatcher.endWriteCapture(sequence: sequence) }
        }

        return try await finishWrite(
            userBytes: userBytes,
            requestPayload: requestPayload,
            writeData: writeData,
            serverSSS: serverSSS,
            writeContinueStream: writeContinueStream,
            retryPolicy: retryPolicy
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

/// Whether the caller of a write was cancelled, and since when.
private actor WriteAbandonment {
    /// How long a server that shows no sign of life may hold up a cancelled caller.
    static let patience: Duration = .seconds(10)
    private var deadline: ContinuousClock.Instant?

    /// Starts the wait; `progress` starts a running wait again.
    func begin() { deadline = deadline ?? .now + Self.patience }
    func progress() { if deadline != nil { deadline = .now + Self.patience } }
    var isOver: Bool { deadline.map { $0 <= .now } ?? false }
}

private extension ASPClient {
    /// Runs ``handleWriteFlow(userBytes:requestPayload:writeData:serverSSS:writeContinueStream:retryPolicy:abandonment:)``
    /// to its end even if the caller is cancelled.
    ///
    /// The server asks for the data with WriteContinue and repeats that until it is answered (*Inside
    /// AppleTalk, 2nd Ed.*, Ch. 11, "Timeouts and retry counts"). A write given up in between would leave
    /// it waiting, and the session blocked, until the session closes. One write is at most a quantum
    /// (4,624 bytes), so finishing it is quick; the caller notices the cancellation before the next one.
    func finishWrite(
        userBytes: UInt32,
        requestPayload: Data,
        writeData: Data,
        serverSSS: AppleTalkAddress,
        writeContinueStream: AsyncStream<WriteContinueRequest>,
        retryPolicy: ATPRetryPolicy
    ) async throws -> ASPWriteResponse {
        let abandonment = WriteAbandonment()
        let write = Task {
            try await handleWriteFlow(
                userBytes: userBytes,
                requestPayload: requestPayload,
                writeData: writeData,
                serverSSS: serverSSS,
                writeContinueStream: writeContinueStream,
                retryPolicy: retryPolicy,
                abandonment: abandonment
            )
        }
        return try await withTaskCancellationHandler {
            try await write.value
        } onCancel: {
            Task { await abandonment.begin() }
        }
    }

    /// Execute an ASP write transaction (`SPWrite` or `SPCommand` + `SPWriteContinue`) with
    /// full ATP XO `TReq` retries per *Inside AppleTalk, Second Edition*, Chapter 9 (pp. 9-22–9-23)
    /// & Chapter 11 (pp. 11-32–11-34) and System 7.6.1 `.XPP` (`DRVR:40`, `0x724`).
    ///
    /// A single ATP `transactionID` is allocated and registered before transmission so every retry
    /// carries the same XO TID (preventing duplicate execution on the server). Concurrently, Task 1
    /// responds to inbound `WriteContinue` requests while Task 2 drives ATP retries and waits for
    /// the final `WriteReply` `TResp` before issuing `TRel`.
    func handleWriteFlow(
        userBytes: UInt32,
        requestPayload: Data,
        writeData: Data,
        serverSSS: AppleTalkAddress,
        writeContinueStream: AsyncStream<WriteContinueRequest>,
        retryPolicy: ATPRetryPolicy,
        abandonment: WriteAbandonment
    ) async throws -> ASPWriteResponse {
        // Actor-isolated write transfer progress shared between WriteContinue responder and retry loop.
        // Per Inside AppleTalk, 2nd Ed., Ch. 9 ("Exactly-Once Transactions", pp. 9-12–9-15) and
        // Ch. 11 ("SPWrite", pp. 11-16–11-18), each server WriteContinue is an XO ATP transaction:
        // if a Classic Mac NIC drops one TResp packet from an 8-packet burst, the server retransmits
        // the SAME WriteContinue TID with an updated ATP bitmap (e.g. 0x80 for missing seq 7).
        // Caching sent chunks by TID lets us retransmit strictly the requested missing packets
        // without advancing `offset` (preventing both infinite hangs and silent corruption).
        actor WriteState {
            var offset = 0
            var progressCount = 0
            var duplicateResendCount = 0
            var sentChunksByTID: [UInt16: Data] = [:]

            /// Returns `(chunk, isRetransmission)` for an inbound `WriteContinue` request.
            func resolveChunk(
                for request: WriteContinueRequest,
                writeData: Data
            ) -> (chunk: Data, isRetransmission: Bool)? {
                if let cached = sentChunksByTID[request.transactionID] {
                    duplicateResendCount += 1
                    // Count a bounded number of legitimate XO packet-loss retransmissions as progress
                    // so Task 2 lets ATP recovery finish without allowing an infinite hang.
                    if duplicateResendCount <= 8 {
                        progressCount += 1
                    }
                    return (cached, true)
                }

                // WriteContinueReply data rides in ATP response packets of at most 578 bytes
                // each (Inside AppleTalk 11-34), bounded by the request's bitmap.
                let packetsAllowed = max(1, (~request.bitmap).trailingZeroBitCount)
                let replyLimit = min(request.bufferSize, packetsAllowed * ATPPacketBuilder.maxUserData)
                guard let chunkResult = ASPWriteChunkCalculator.calculateChunk(
                    dataSize: writeData.count,
                    currentOffset: offset,
                    requestedBufferSize: replyLimit
                ) else {
                    return nil
                }

                // Slice relative to `writeData.startIndex` so sliced `Data` buffers never trap.
                let chunkStart = writeData.startIndex + chunkResult.range.lowerBound
                let chunk = writeData.subdata(in: chunkStart..<(chunkStart + chunkResult.chunkSize))
                offset += chunkResult.chunkSize
                sentChunksByTID[request.transactionID] = chunk
                progressCount += 1
                duplicateResendCount = 0
                return (chunk, false)
            }

            func currentOffset() -> Int { offset }
            func currentProgressCount() -> Int { progressCount }
        }
        let state = WriteState()
        let initialBitmap = ATPPacketBuilder.bitmapAll

        // Allocate one XO transaction ID and register before transmitting (Inside AppleTalk Ch. 9 p. 9-22).
        let transactionID = await atpClient.allocateTransactionID()
        await dispatcher.beginTransaction(transactionID, bitmap: initialBitmap)

        // Use TaskGroup to concurrently handle WriteContinue requests and run the ATP retry loop.
        return try await withThrowingTaskGroup(of: ASPWriteResponse?.self) { group in
            // Task 1: Handle WriteContinue requests (and XO bitmap retransmissions) from the stream
            group.addTask {
                for await request in writeContinueStream {
                    guard let resolved = await state.resolveChunk(for: request, writeData: writeData) else {
                        // No more data to send and not a known XO TID
                        continue
                    }

                    let newOffset = await state.currentOffset()
                    if resolved.isRetransmission {
                        self.logger.debug("Write: Retransmitting WriteContinue TID=0x\(request.transactionID.hex(4)) bitmap=0x\(request.bitmap.hex(2)) (\(resolved.chunk.count)B cached)")
                    } else {
                        self.logger.trace("Write: Responding to WriteContinue TID=0x\(request.transactionID.hex(4)) with \(resolved.chunk.count) bytes (offset now \(newOffset))")
                    }

                    try await self.atpClient.sendResponsePackets(
                        destination: request.destination,
                        transactionID: request.transactionID,
                        userBytes: 0,
                        payload: resolved.chunk,
                        bitmap: request.bitmap
                    )
                }
                // Stream ended without getting final response
                return nil
            }

            // Task 2: Transmit initial TReq with retries per .XPP (DRVR:40, 0x724) and wait for final TResp.
            group.addTask {
                var retryState = ATPRetryState(policy: retryPolicy)
                var wanted = initialBitmap
                var statusResends = 0

                while case .retry(let timeout, let attempt, _) = retryState.evaluateRetry() {
                    var sendAgain = true
                    while sendAgain {
                        sendAgain = false
                        // WriteContinue exchanges already counted; each one buys one more wait.
                        var progressSeen = await state.currentProgressCount()
                        try await self.atpClient.sendExistingTransactionRequest(
                            destination: serverSSS,
                            transactionID: transactionID,
                            userBytes: userBytes,
                            payload: requestPayload,
                            exactlyOnce: true,
                            bitmap: wanted
                        )

                        waitLoop: while true {
                            switch await self.dispatcher.waitForTransaction(transactionID, timeoutSeconds: timeout) {
                            case .response(let response):
                                self.logger.debug("Write: Got final response resultCode=0x\(response.userBytes.hex(8))")
                                // Send TRel to the responder's ATP socket (`TResp.source`, falling
                                // back to `serverSSS`) per Inside AppleTalk, 2nd Ed., Ch. 9 p. 9-23 Step 7.
                                let trelDestination = response.source ?? serverSSS
                                try? await self.atpClient.sendTRel(destination: trelDestination, transactionID: transactionID)
                                return ASPWriteResponse(resultCode: response.userBytes, payload: response.payload)
                            case .resendRequested where statusResends < ATPClient.maxStatusResends:
                                statusResends += 1
                                wanted = await self.dispatcher.missingBitmap(for: transactionID) ?? wanted
                                sendAgain = true
                                break waitLoop
                            case .resendRequested, .timedOut:
                                // The dispatcher stopped or dropped the transaction: no reply can
                                // come, and `waitForTransaction` would return at once forever.
                                guard await self.dispatcher.isTransactionPending(transactionID),
                                      await self.isSessionOpen() else {
                                    throw AFPError.notConnected
                                }
                                // If WriteContinue exchanges progressed since the last look, the server
                                // is alive: keep waiting without re-sending the TReq, and give the reply
                                // a full set of retries once they stop. Without new progress the reply
                                // may be lost, so re-send the TReq with the same TID; the server's XO
                                // transaction list then repeats it (Inside AppleTalk, 2nd Ed., Ch. 9
                                // pp. 9-12-9-15).
                                let progressNow = await state.currentProgressCount()
                                if progressNow > progressSeen {
                                    progressSeen = progressNow
                                    await abandonment.progress()
                                    retryState.reset()
                                    break
                                }
                                // The caller gave up, and so did the server, it seems.
                                if await abandonment.isOver { throw CancellationError() }
                                break waitLoop
                            }
                        }
                    }

                    wanted = await self.dispatcher.missingBitmap(for: transactionID) ?? wanted
                    self.logger.warning("ASPWrite ATP timeout after \(timeout.fixed(1))s (attempt \(attempt + 1)), TID=0x\(transactionID.hex(4))")
                    await self.dispatcher.deliveryFailed(to: serverSSS)
                }

                // Thrown, not returned: the WriteContinue task is still waiting on its stream,
                // which ends only after this flow does.
                throw ATPResponseTimeout(attempts: retryPolicy.totalAttempts)
            }

            // Wait for the final response. The retry task ends the flow by returning it or throwing.
            do {
                for try await result in group {
                    if let response = result {
                        group.cancelAll()
                        return response
                    }
                }
            } catch {
                group.cancelAll()
                await self.dispatcher.endTransaction(transactionID)
                throw error
            }

            // Unreachable while the retry task either returns a response or throws.
            group.cancelAll()
            await self.dispatcher.endTransaction(transactionID)
            throw ATPResponseTimeout(attempts: retryPolicy.totalAttempts)
        }
    }
}
