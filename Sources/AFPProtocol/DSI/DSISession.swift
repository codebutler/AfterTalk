// DSISession.swift
// AFPProtocol

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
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

/// A session with a file server over TCP (Data Stream Interface, port 548): sends requests, matches the replies and
/// keeps the session alive. A ``DSIFrameTransport`` carries the packets.
public actor DSISession: AFPTransport {
    private let logger = Logger(label: "com.codebutler.aftertalk.fs.dsi")

    // Frame transport for I/O
    private let frameTransport: any DSIFrameTransport

    // Connection state
    private var isConnected = false
    private var requestID: UInt16 = 0
    /// Monotonic generation incremented on connect/disconnect so a stale receive loop
    /// from a previous TCP connection (e.g. `DSIGetStatus` before reconnect) cannot tear
    /// down or deliver frames to a freshly established session.
    private var connectionGeneration: UInt64 = 0

    // Pending request tracking
    private var pendingRequests: [UInt16: CheckedContinuation<DSIResponse, any Error>] = [:]
    private var requestTimeoutTasks: [UInt16: Task<Void, Never>] = [:]
    private let requestTimeoutSeconds: TimeInterval = 30.0

    // Session parameters negotiated during open
    private var serverRequestQuantum: UInt32 = 65536
    private var serverAttentionQuantum: UInt32 = 1024
    private var serverSessionID: UInt32 = 0

    /// The largest write this session will send in one request.
    ///
    /// A server that advertises a request quantum is taken at its word, less
    /// room for the DSI and AFP headers. A server that advertises none gets the
    /// conservative default: AFP 2.x servers predate the option, and Mac OS 9
    /// closes the session rather than refusing a write that is too large.
    public private(set) var maximumWriteSize: Int = DSISession.conservativeWriteSize

    /// Small enough for an AFP 2.x server that never states a limit.
    static let conservativeWriteSize = 4096
    /// No benefit to going above this even when a server allows it.
    static let maximumSupportedWriteSize = 64 * 1024
    /// Room for the DSI header and the FPWrite command block.
    private static let writeHeaderAllowance = 256

    // Background tasks
    private var tickleTask: Task<Void, Never>?
    private var recvTask: Task<Void, Never>?
    private var attentionHandlers: [@Sendable (UInt16) -> Void] = []
    /// How many answers to the server's own requests wait until it reads them.
    private var waitingAnswers = 0
    /// A server that sends requests without reading the answers must not fill the memory with them. One that works
    /// has one or two open. The answers beyond this are left out.
    private static let maxWaitingAnswers = 8
    /// The longest that ``disconnect()`` waits for the server to take the last packet.
    private static let closeSessionSeconds: UInt64 = 2

    /// Register a callback invoked with the 16-bit `AFPUserBytes` attention code whenever
    /// the server sends a `DSIAttention` request (DSI command `8`, `Flags = 0x00`).
    /// Multiple handlers may be registered and are invoked in registration order.
    public func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) async {
        attentionHandlers.append(handler)
    }

    // Request serialization - Mac OS 9 AFP server doesn't handle pipelining well
    private var requestInFlight = false
    private var waitingRequests: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
    private var lastWaitingID: UInt64 = 0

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

    private var isConnecting = false

    /// Connect to the AFP server
    public func connect() async throws {
        guard !isConnected, !isConnecting else {
            throw DSIError.alreadyConnected
        }

        isConnecting = true
        connectionGeneration &+= 1
        let gen = connectionGeneration
        defer {
            if connectionGeneration == gen {
                isConnecting = false
            }
        }

        #if os(macOS)
        unsafe os_log(.error, log: dsiLog, "DSI: Starting connection via frame transport")
        #endif
        logger.info("Connecting via frame transport")

        // The loop of the previous connection may still be about to ask the transport for a frame. It would
        // take the first reply of this connection, so wait until it has seen that its connection is closed.
        if let previous = recvTask {
            recvTask = nil
            previous.cancel()
            await previous.value
            guard connectionGeneration == gen else { throw DSIError.connectionClosed }
        }

        try await frameTransport.connect()
        guard connectionGeneration == gen else {
            await frameTransport.disconnect()
            throw DSIError.connectionClosed
        }
        isConnected = true

        // Start background recv loop to process incoming frames for this generation
        startRecvLoop(generation: gen)

        logger.info("Connection established")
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

        if let quantum = result.requestQuantum, quantum > UInt32(Self.writeHeaderAllowance) {
            // Clamp in UInt32 space before converting to Int so a remote server advertising
            // requestQuantum >= 0x8000_0000 never traps on 32-bit WASI targets.
            let available = quantum - UInt32(Self.writeHeaderAllowance)
            maximumWriteSize = Int(min(available, UInt32(Self.maximumSupportedWriteSize)))
        } else {
            maximumWriteSize = Self.conservativeWriteSize
        }

        // Start tickle timer to keep connection alive
        startTickleTimer()

        let quantumNote = result.requestQuantum.map { "\($0)" } ?? "unstated"
        logger.info("DSI session established, attention quantum: \(self.serverAttentionQuantum), request quantum: \(quantumNote), write size: \(self.maximumWriteSize)")
    }

    /// Disconnect from the server
    public func disconnect() async {
        logger.debug("Disconnecting")

        connectionGeneration &+= 1
        let wasConnected = isConnected
        isConnecting = false
        isConnected = false

        // Cancel background tasks first
        tickleTask?.cancel()
        tickleTask = nil
        recvTask?.cancel()  // `connect()` waits for its end.

        // Fail pending requests immediately so callers do not stall during teardown
        failAllPendingRequests(with: DSIError.connectionClosed)

        // Send the close session packet. It waits behind everything that is not sent yet, and a server that has
        // stopped reading would keep it there for ever, so closing the connection ends the wait.
        let transport = frameTransport
        if wasConnected {
            let limit = Task {
                do { try await Task.sleep(nanoseconds: Self.closeSessionSeconds * 1_000_000_000) } catch { return }
                await transport.disconnect()
            }
            try? await transport.send(DSIPacketBuilder.closeSessionPacket())
            limit.cancel()
            await limit.value
        }

        // Close the connection
        await transport.disconnect()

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

    /// Answers a request of the server, unless too many answers wait already.
    private func answer(_ what: String, _ send: @escaping @Sendable () async throws -> Void) {
        guard waitingAnswers < Self.maxWaitingAnswers else { return }
        waitingAnswers += 1
        Task {
            do {
                try await send()
                logger.trace("Answered the server's \(what)")
            } catch {
                logger.warning("Failed to answer the server's \(what): \(error)")
            }
            waitingAnswers -= 1
        }
    }

    // MARK: - Request Serialization

    /// Wait until no other request is in flight (baton-passing prevents concurrent wakeups)
    private func acquireRequestSlot() async throws {
        guard requestInFlight else {
            requestInFlight = true
            return
        }
        lastWaitingID += 1
        let id = lastWaitingID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waitingRequests.append((id, $0)) }
        } onCancel: {
            Task { await self.stopWaiting(id) }
        }
    }

    /// Ends the wait of a cancelled request. The one in flight may belong to another task and take its whole time limit.
    private func stopWaiting(_ id: UInt64) {
        guard let index = waitingRequests.firstIndex(where: { $0.id == id }) else { return }
        waitingRequests.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    /// Signal that the current request is complete (passes baton directly to next waiter)
    private func releaseRequestSlot() {
        if !waitingRequests.isEmpty {
            let next = waitingRequests.removeFirst()
            next.continuation.resume()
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
        try await acquireRequestSlot()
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
        // FPLogin (18), FPLoginCont (19), FPOpenVol (24 - may contain volume password),
        // FPChangePassword (36), FPLoginExt (63)
        return afpCode == 18 || afpCode == 19 || afpCode == 24 || afpCode == 36 || afpCode == 63
    }

    private func sendCommandInternal(
        _ command: DSICommand,
        payload: Data,
        writeOffset: UInt32 = 0
    ) async throws -> DSIResponse {
        guard isConnected else {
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

        // `disconnect()` restarts request IDs, so the next connection reuses this ID. The tasks
        // below can still be running by then, and must only ever fail this connection's request.
        let gen = connectionGeneration

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Register pending request before sending
                pendingRequests[reqID] = continuation

                // Start per-request timeout task
                requestTimeoutTasks[reqID] = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: timeoutNs)
                    } catch {
                        // Cancelled because the request already finished: not a timeout.
                        return
                    }
                    await self?.failPendingRequest(reqID, generation: gen, error: DSIError.timeout)
                }

                // Send via frame transport; route failures through the actor so continuation resumes at most once
                let transport = self.frameTransport
                let dataToSend = packet
                Task { [weak self] in
                    do {
                        try await transport.send(dataToSend)
                    } catch {
                        await self?.failPendingRequest(reqID, generation: gen, error: error)
                    }
                }
            }
        } onCancel: { [weak self] in
            Task {
                await self?.failPendingRequest(reqID, generation: gen, error: CancellationError())
            }
        }
    }

    private func nextRequestID() -> UInt16 {
        requestID &+= 1
        if requestID == 0 { requestID = 1 }  // Skip 0
        return requestID
    }

    /// Fails one outstanding request, if it is still waiting on the connection that sent it.
    ///
    /// A DSI request ID only identifies a request within one connection: the server echoes it in
    /// the reply header (AppleShare over TCP/IP), and `disconnect()` resets the counter.
    /// - Parameters:
    ///   - id: The DSI request ID.
    ///   - generation: `connectionGeneration` when the request was sent. Requests from an earlier
    ///     connection were already failed when that connection closed, so a mismatch is ignored.
    ///   - error: The error to throw to the caller.
    private func failPendingRequest(_ id: UInt16, generation: UInt64, error: any Error) {
        guard generation == connectionGeneration else { return }
        requestTimeoutTasks.removeValue(forKey: id)?.cancel()
        if let continuation = pendingRequests.removeValue(forKey: id) {
            continuation.resume(throwing: error)
        }
    }

    private func failAllPendingRequests(with error: any Error) {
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

    // MARK: - Receive Loop

    /// Background task that continuously receives frames from the transport
    /// and dispatches them to the appropriate handler
    private func startRecvLoop(generation: UInt64) {
        recvTask?.cancel()
        recvTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }

                do {
                    let frameData = try await self.frameTransport.recv()
                    await self.handleIncomingFrame(frameData, generation: generation)
                } catch {
                    if !Task.isCancelled {
                        await self.handleConnectionError(error, generation: generation)
                    }
                    break
                }
            }
        }
    }

    /// Process an incoming DSI frame
    private func handleIncomingFrame(_ frameData: Data, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        // Parse the DSI header from the frame
        guard let header = try? DSIHeader(data: frameData) else {
            logger.warning("Received invalid DSI frame (\(frameData.count) bytes)")
            return
        }

        let payloadStart = DSIHeader.size
        // Use `dropFirst` so non-zero `startIndex` Data slices never trap out-of-bounds.
        let payload = frameData.count > payloadStart
            ? Data(frameData.dropFirst(payloadStart))
            : Data()

        logger.trace("Received DSI \(header.command) (\(header.isReply ? "reply" : "request")) id=\(header.requestID)")
        debugHexDump("DSI RECV header", Data(frameData.prefix(DSIHeader.size)))
        if !payload.isEmpty {
            debugHexDump("DSI RECV payload", payload)
        }

        switch header.command {
        case .tickle:
            // Only respond to server tickle REQUESTS (flags == 0x00), never replies
            guard header.isRequest else { return }
            answer("tickle") { [weak self] in try await self?.sendTickle() }

        case .attention:
            // Only server-initiated DSIAttention REQUESTS (flags == 0x00) are valid notifications;
            // ignore stray replies. Verified against AppleShare Client 3.8.8 (mDog 128 AppleShareCFM,
            // TSession::DoReadPacket @ 10000c10 & TSession::DoSendAttnReply @ 10003724): client MUST
            // immediately transmit a 16-byte DSI Reply (flags=1, cmd=8, reqID=serverReqID, err=0, len=0, res=0)
            // before dispatching the 2-byte AFPUserBytes payload to upper layers.
            guard header.isRequest else {
                logger.debug("Ignoring unexpected DSIAttention reply id=\(header.requestID)")
                return
            }
            let replyPacket = DSIPacketBuilder.attentionReplyPacket(requestID: header.requestID)
            let transport = self.frameTransport
            answer("attention \(header.requestID)") { try await transport.send(replyPacket) }
            handleAttention(payload: payload)

        case .closeSession:
            // Verified against AppleShare Client 3.8.8 (mDog 128 AppleShareCFM, TSession::DoReadPacket @ 10000c10
            // -> DoSendCloseReply): if server sent a DSICloseSession REQUEST (flags == 0x00, cmd == 1),
            // immediately send the 16-byte DSICloseSession Reply (flags=1, cmd=1, reqID=serverReqID)
            // before tearing down local session state.
            guard header.isRequest else {
                logger.trace("Ignoring DSICloseSession reply id=\(header.requestID)")
                return
            }
            guard isConnected else { return }
            logger.info("Server closed DSI session (reqID=\(header.requestID))")
            let closeReply = DSIPacketBuilder.closeSessionReplyPacket(requestID: header.requestID)
            let transport = self.frameTransport
            answer("close") { try await transport.send(closeReply) }
            handleConnectionError(DSIError.sessionClosed, generation: generation)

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

    /// Process a server-initiated `DSIAttention` frame (DSI command `8`, `flags = 0x00`).
    ///
    /// Verified from AppleShare Client 3.8.8 (`AppleShare` `mDog 128` `AppleShareCFM`,
    /// `TSession::DoSendAttnReply @ 10003724` & `TSession::DoReadPacket @ 10000c10`): the caller
    /// sends the mandatory 16-byte DSI Reply (`flags=1, cmd=8, reqID=serverReqID, err=0, len=0, res=0`)
    /// immediately upon receiving the header, and then passes the 2-byte big-endian `AFPUserBytes`
    /// attention code (AFP 2.1 pp. 10–12) to registered upper-layer handlers.
    private func handleAttention(payload: Data) {
        // AFP attention quantum is 2 bytes (big-endian UInt16); drop truncated frames instead of
        // synthesizing 0x0000 (reserved / illegal attention code per AFP 2.1 p. 12).
        guard payload.count >= 2 else {
            logger.warning("Ignoring truncated DSIAttention payload (\(payload.count) bytes)")
            return
        }
        // Parse 16-bit attention flags (0xF000 upper 4 bits + 0x0FFF low 12-bit countdown/status)
        let flags = DSIResponseParser.parseAttentionFlags(payload)
        for handler in attentionHandlers {
            handler(flags.rawValue)
        }

        // Log each flag condition
        for description in DSIResponseParser.describeAttentionFlags(flags) {
            if flags.isShutdownNotification {
                logger.warning("\(description)")
            } else {
                logger.info("\(description)")
            }
        }
    }

    private func handleConnectionError(_ error: any Error, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        logger.error("DSI handleConnectionError: \(error) (pending requests: \(pendingRequests.count))")
        isConnected = false

        tickleTask?.cancel()
        tickleTask = nil

        failAllPendingRequests(with: error)

        logger.critical("DSI handleConnectionError: Connection closed")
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
