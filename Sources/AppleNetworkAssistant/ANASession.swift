// ANASession.swift
// AppleNetworkAssistant
//
// Authenticated `NetCommander` session actor managing the datagram demultiplexing reader loop,
// RPC retransmission, keepalive/ping, and workstation administration opcodes (`0x0C`, `0x12`,
// `0x14`/`0x01`, `0x16`, `0x1E`, `0x1F`, `0x26`, `0x29`, `0x2C`, `0x2D`/`0x2E`, `0x3D`,
// `0x41`, `0x42`, `0x7D02`).
//
// Authoritative reverse-engineered specifications (`docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`):
// - Transport & Dispatch: `PROC_600.bin` `FUN_10001888`, `FUN_10005608`; `ARD Agent` `FUN_0000584c`.
// - Status & Admin RPCs: `ARD Agent` `FUN_000072fc`, `Handler_0x12`, `Handler_0x2d @ 0x0001e190`, `FUN_0000e904`.
// - Screen Sharing & Input extensions live in `ANASession+ScreenControl.swift`.

import Foundation
import AppleTalkCore
import Logging

// MARK: - Authenticated NetCommander Session Actor

/// An authenticated `NetCommander` session over AppleTalk DDP (`socket 0x27`, `type 0xAF`)
/// or IPv4 UDP (`port 3283`).
///
/// Demultiplexes:
/// - Synchronous RPC replies on `handlerID == 0x0000` (keyed by `echoedOpcode`)
/// - Unsolicited `0x01` workstation status replies & `0x2E` ping replies
/// - Live `0x03` screen-sharing streams (with automatic 32-packet `0x05` ACK/NACK selective-repeat ARQ)
/// - Unified `0x20` mouse & keyboard input (cleartext 40 B on Classic, AES-128-ECB 48 B on ARD 1.2 DHEX)
public actor ANASession {
    /// Remote workstation endpoint metadata.
    public nonisolated let endpoint: ANAClientEndpoint
    /// Authentication tier negotiated during `0x7D01` → `0x7D00`.
    public nonisolated let authTier: ANAAuthTier
    /// Authenticated session metadata returned in the 56-byte `0x7D00` reply.
    public nonisolated let loginReply: ANALoginReply
    /// Whether `0x20` keyboard/mouse input events are encrypted with AES-128-ECB (ARD 1.2 DHEX).
    public nonisolated var isInputEncrypted: Bool { sessionCipher != nil }

    internal let transport: any ANADatagramTransport
    internal let sessionCipher: ANACrypto.AES128ECB?
    private let requestTimeout: Duration

    private var readerTask: Task<Void, Never>?
    /// Runs ``doUpkeep()`` from time to time.
    private var upkeepTask: Task<Void, Never>?
    private let upkeep: Upkeep
    private var lastKeepalive = ContinuousClock.now
    /// Started by ``checkLogin()``.
    private var loginCheck: Task<Bool, Never>?
    /// When the workstation last sent a part of its screen, or answered while the screen stayed as it was.
    internal var lastSignOfLife = ContinuousClock.now
    var unansweredProbes = 0
    internal var isClosed: Bool = false

    /// A command that waits for its reply.
    private struct PendingRPC {
        let continuation: CheckedContinuation<Data, any Error>
        /// Whether a reply can be the one to this command.
        let isAnswer: @Sendable (Data) -> Bool
    }

    /// Commands that wait for a reply, by echoed opcode (`handlerID == 0x0000`).
    private var pendingRPCs: [UInt16: [PendingRPC]] = [:]
    /// RPC opcodes whose pending request was retransmitted, so the workstation may answer twice.
    private var retransmittedRPCs: Set<UInt16> = []
    /// Opcodes for which one duplicate reply is still expected, with the time after which it no
    /// longer is. A reply carries only the echoed opcode (`0x0000` envelope, `PROC_600.bin`
    /// `FUN_10001888`), so without this a late duplicate would complete the next call.
    private var duplicateReplyDeadlines: [UInt16: ContinuousClock.Instant] = [:]
    /// Pending direct-opcode continuations (e.g., `0x01` status reply, `0x2E` ping reply).
    private var pendingDirect: [UInt16: [CheckedContinuation<Data, any Error>]] = [:]

    /// Latest `0x17` and `0x3A` report datagrams, keyed by opcode.
    private var receivedReports: [UInt16: Data] = [:]

    /// Active screen-sharing state (`0x23` / `0x03` / `0x05`).
    internal var activeScreenSessionID: UInt16 = 0
    internal var activeScreenControlMode: ANAScreenControlMode = .observe
    internal var screenFramebuffer: ANAFramebuffer?
    internal var screenARQ: ANAScreenARQReceiver?
    internal var screenStreamContinuation: AsyncStream<ANAScreenFrame>.Continuation?
    /// Set while ``stopObserving()`` runs.
    internal var screenStopTask: Task<Void, Never>?
    /// How often ``stopObserving()`` was called, so that a start that is still under way notices it.
    internal var screenStopCount = 0
    /// Active outbound Share Screen broadcast session (`0x23 sub=4` -> `0x03` -> `0x05` ARQ).
    internal var activeShareScreenSession: ANAShareScreenSession?
    /// Classic `0x03 sub=2/3` per-batch received packet bitmap (`PROC_501.bin` `FUN_10002448`:
    /// bit `pktIdx` = `1 << pktIdx` for `pktIdx` in `0...min(31, lastPacketIndex)`).
    /// `nil` until the first packet of a batch arrives.
    internal var classicBatchFrameSeq: UInt32?
    internal var classicBatchReceivedMask: UInt32 = 0
    /// Whether the batch holds the `endOfFrame` packet that reaches the bottom of the screen.
    internal var classicBatchEndsPicture = false
    internal var screenTilesApplied: Int = 0
    /// Whether the workstation has sent its whole screen since the last `0x23 sub=1` start.
    internal var screenPictureComplete = false

    /// Active audio announce/talk state (`0x32` / `0x33`; `ANAAudioSession.swift`).
    internal var activeAudioMode: ANAAudioMode?
    internal var audioStreamContinuation: AsyncStream<Data>.Continuation?

    /// Strictly increasing per-session `0x20` input event sequence counter (starts at 2 per `Remote Desktop`).
    internal var inputSequence: UInt32 = 2
    /// When the last `0x20` input event was sent.
    internal var lastInputSent: ContinuousClock.Instant?
    /// Active real-time Text Chat session (`0x0035` / `0x0036`), if open.
    internal var activeChatSession: ANAChatSession?
    /// Deduplication transaction ID for `0x42` Open Application / Item.
    /// Starts at random: clients 3.6.1 and 4.0.3 also compare it with the last session's, and answer
    /// a repeated ID with the earlier result instead of opening anything.
    private var openItemTxID = UInt32.random(in: 1...0x7FFF_FFFF)
    /// Active Copy Items (`0x28`/`0x0F`/`0x2A`/`0x02`/`0x2B`) session counter and ACK queue.
    internal var nextFileTransferSessionID: UInt16 = 0x1001
    /// How long a Mac may answer "wait" to one part of a copy before the copy is given up.
    internal var copyWaitLimit: Duration = .seconds(120)
    /// Whether a Copy Items transfer runs on this session, and the ones waiting for it to end.
    internal var isCopyingItem = false
    internal var copyItemTurns: [CheckedContinuation<Void, Never>] = []
    internal var fileTransferAckQueue: [ANAFileTransferAck] = []
    internal var fileTransferAckWaiter: CheckedContinuation<ANAFileTransferAck?, Never>?
    internal var fileCopyProgressContinuation: AsyncStream<ANAFileCopyProgress>.Continuation?

    internal init(
        endpoint: ANAClientEndpoint,
        transport: any ANADatagramTransport,
        authTier: ANAAuthTier,
        loginReply: ANALoginReply,
        sessionCipher: ANACrypto.AES128ECB?,
        requestTimeout: Duration,
        upkeep: Upkeep = Upkeep()
    ) {
        self.endpoint = endpoint
        self.transport = transport
        self.authTier = authTier
        self.loginReply = loginReply
        self.sessionCipher = sessionCipher
        self.requestTimeout = requestTimeout
        self.upkeep = upkeep
    }

    deinit {
        readerTask?.cancel()
        upkeepTask?.cancel()
        screenStreamContinuation?.finish()
        audioStreamContinuation?.finish()
    }

    /// Whether the session is currently open.
    public var connected: Bool { !isClosed }

    /// Whether an opcode `0x23` screen-sharing observe/control stream is currently active.
    public var isObserving: Bool { activeScreenSessionID != 0 }

    /// Whether an opcode `0x0035`/`0x0036` real-time Text Chat session is currently active.
    public var isChatting: Bool { activeChatSession != nil }

    /// The negotiated control mode (`.observe` vs `.control`) for the active screen stream.
    public var screenControlMode: ANAScreenControlMode { activeScreenControlMode }

    /// Snapshot of the latest composited remote framebuffer, if screen sharing has started.
    public var currentFramebuffer: ANAFramebuffer? { screenFramebuffer }

    /// Cumulative number of 32×32 tiles or legacy rects applied across the active screen session.
    public var totalScreenTilesApplied: Int { screenTilesApplied }

    /// Start the background datagram demultiplexing reader loop.
    internal func startReaderLoop() {
        guard readerTask == nil, !isClosed else { return }
        startUpkeep()
        let xport = self.transport
        readerTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    guard let dgram = try await xport.receive() else {
                        await self?.handleTransportClosed(error: ANAClientError.sessionClosed)
                        return
                    }
                    await self?.dispatchIncoming(dgram)
                } catch {
                    await self?.handleTransportClosed(error: error)
                    return
                }
            }
        }
    }

    // MARK: - Keeping the Session Alive

    /// How often a session does what keeps it alive.
    internal struct Upkeep: Sendable {
        var interval: Duration = .seconds(10)
        /// The workstation forgets a session after 120 seconds without a packet
        /// (`docs/reverse-engineering/01-ana-ard.md` §3.4, "Session Idle Timeout").
        var keepaliveInterval: Duration = .seconds(50)
        /// How long an observed screen may send nothing before the workstation is asked whether it is still there.
        var screenSilence: Duration = .seconds(10)
    }

    private func startUpkeep() {
        let interval = upkeep.interval
        upkeepTask = Task { [weak self] in
            while (try? await Task.sleep(for: interval)) != nil {
                guard let self else { return }
                await self.doUpkeep()
            }
        }
    }

    private func doUpkeep() async {
        guard !isClosed, !isDisconnecting else { return }
        if ContinuousClock.now - lastKeepalive >= upkeep.keepaliveInterval {
            lastKeepalive = .now
            try? await sendKeepalive()
        }
        // An unchanged screen sends nothing, and neither does a Mac that was switched off.
        guard isObserving, ContinuousClock.now - lastSignOfLife >= upkeep.screenSilence else { return }
        let askedAt = ContinuousClock.now
        switch await probeLogin() {
        case .loggedIn:
            lastSignOfLife = .now
            unansweredProbes = 0
        case .loggedOut:
            await endLostSession()
        case .silent:
            // Its screen may have gone on while the question was lost.
            guard lastSignOfLife < askedAt else { return }
            unansweredProbes += 1
            if unansweredProbes >= 3 { await endLostSession() }
        }
    }

    private enum LoginState { case loggedIn, loggedOut, silent }

    /// Asks the workstation whether it still knows this session.
    private func probeLogin() async -> LoginState {
        do {
            _ = try await getPrivileges()
            return .loggedIn
        } catch ANAClientError.timeout {
            return .silent
        } catch ANAClientError.remoteError(.unauthenticated, _) {
            return .loggedOut
        } catch {
            return isClosed ? .loggedOut : .loggedIn
        }
    }

    /// Whether the workstation still answers and knows this session. If not, the session is closed.
    ///
    /// A workstation forgets its sessions when it restarts. Ask after a command that got no answer, because one lost
    /// answer alone proves nothing.
    @discardableResult
    public func checkLogin() async -> Bool {
        if let loginCheck { return await loginCheck.value }
        let check = Task {
            let isLoggedIn = await probeLogin() == .loggedIn
            if !isLoggedIn { await endLostSession() }
            loginCheck = nil
            return isLoggedIn
        }
        loginCheck = check
        return await check.value
    }

    /// Closes a session that the workstation has already forgotten, without a logout.
    private func endLostSession() async {
        guard !isClosed else { return }
        Self.logger.info("The workstation no longer knows this session")
        handleTransportClosed(error: ANAClientError.sessionClosed)
        await transport.close()
    }

    // MARK: - Status, Privileges, Inventory & Administration Opcodes

    /// Poll the workstation's live 226-byte status beacon (`0x14` → `0x01`; `FUN_000072fc`).
    public func pollStatus(priority: UInt8 = 3) async throws -> ANAWorkstationStatus {
        let req = ANADatagram(
            handlerID: ANAOpcodes.statusPoll,
            payload: ANAWireCodec.encodeStatusPoll(priority: priority)
        )
        let body = try await sendDirectRequest(req, expectHandlerID: ANAOpcodes.statusReply)
        do {
            return try ANAWireCodec.decodeWorkstationStatus(body)
        } catch let wire as ANAWireError {
            throw ANAClientError.wireError(wire)
        }
    }

    /// Query the authenticated administrator's granted `naprivs` bitmask (`0x12`; `Handler_0x12`).
    public func getPrivileges() async throws -> ANAPrivileges {
        let body = try await sendRPC(handlerID: ANAOpcodes.getPrivileges, payload: Data([0x00]))
        guard body.count >= 4 else {
            if let status = statusFromBody(body), status != .ok {
                throw ANAClientError.remoteError(status, "0x12 Get Privileges failed")
            }
            throw ANAClientError.wireError(.truncatedData(expected: 4, available: body.count))
        }
        return ANAPrivileges(rawValue: ANAWireCodec.readBE32(body, at: 0))
    }

    /// Ask the workstation about itself: `0x01` status, `0x16` → `0x17` System Information and
    /// `0x39` → `0x3A` Hard Disk report. Agents that do not send the reports still give a status.
    public func fetchInventory() async throws -> ANAInventoryReport {
        let status = try await pollStatus()
        let system = (try? await collectReport(
            request: ANAOpcodes.systemInfoReport, payload: ANAWireCodec.encodeSystemInfoRequest(),
            reply: ANAOpcodes.systemInfoReportReply
        )).flatMap { try? ANAWireCodec.decodeSystemInformation($0) }
        // Apple's admin app offers the disk report only for Mac OS 9 and later, so it is optional.
        let volumes = (try? await collectReport(
            request: ANAOpcodes.hardDiskReport, payload: Data(repeating: 0xFF, count: 4),
            reply: ANAOpcodes.hardDiskReportReply
        )).flatMap { try? ANAWireCodec.decodeHardDiskReport($0) } ?? []
        let screenInfo = system == nil ? try? await queryScreenInfo() : nil
        return ANAInventoryReport(
            status: status, system: system, volumes: volumes, screenInfo: screenInfo, endpoint: endpoint
        )
    }

    /// Request a report that the workstation sends as a datagram of its own after its `0x0000` reply.
    ///
    /// - Returns: The report, or `nil` if the workstation accepts the request but sends none.
    private func collectReport(request: UInt16, payload: Data, reply: UInt16) async throws -> Data? {
        receivedReports[reply] = nil
        _ = try await sendStatusRPC(handlerID: request, payload: payload)
        let deadline = ContinuousClock.now + min(requestTimeout, .seconds(4))
        while receivedReports[reply] == nil, ContinuousClock.now < deadline {
            guard !isClosed else { throw ANAClientError.sessionClosed }
            try await Task.sleep(for: .milliseconds(20))
        }
        return receivedReports.removeValue(forKey: reply)
    }

    /// Show an administrator text message on the workstation (`0x1E`; `naprivs & 0x80000001`).
    ///
    /// - Parameters:
    ///   - body: Message text, up to 255 MacRoman characters.
    ///   - computerName: This computer's name, shown on the message's "From:" line.
    @discardableResult
    public func sendMessage(
        _ body: String,
        from computerName: String = "AfterTalk"
    ) async throws -> ANAStatusCode {
        let payload = try ANAWireCodec.encodeSendMessage(ANAMessageRequest(senderComputerName: computerName, body: body))
        return try await sendStatusRPC(handlerID: ANAOpcodes.sendMessage, payload: payload)
    }

    /// Engage (`locked = true`) or release (`locked = false`) the Screen Curtain (`0x1F`; `naprivs & 0x80000002`).
    @discardableResult
    public func setScreenLocked(
        _ locked: Bool,
        message: String = "Screen locked by Administrator."
    ) async throws -> ANAStatusCode {
        let payload = ANAWireCodec.encodeLockScreen(ANAScreenLockRequest(locked: locked, curtainMessage: message))
        let status = try await sendStatusRPC(handlerID: ANAOpcodes.lockScreen, payload: payload)
        if screenFramebuffer != nil {
            screenFramebuffer?.isScreenLocked = locked
        }
        return status
    }

    /// Execute an authentic `0x3D` Power Control action (`1`=Restart, `2`=ShutDown, `3`=ForceRestart,
    /// `4`=ForceShutDown, `5`=Wake, `6`=Sleep; `naprivs & 0x80000080`).
    @discardableResult
    public func performPowerAction(_ action: ANAPowerAction) async throws -> ANAStatusCode {
        let payload = ANAWireCodec.encodePowerControl(action)
        return try await sendStatusRPC(handlerID: ANAOpcodes.powerControl, payload: payload)
    }

    @discardableResult public func restart(force: Bool = false) async throws -> ANAStatusCode {
        try await performPowerAction(force ? .forceRestart : .restart)
    }

    @discardableResult public func shutDown(force: Bool = false) async throws -> ANAStatusCode {
        try await performPowerAction(force ? .forceShutDown : .shutDown)
    }

    @discardableResult public func sleep() async throws -> ANAStatusCode {
        try await performPowerAction(.sleep)
    }

    @discardableResult public func wake() async throws -> ANAStatusCode {
        try await performPowerAction(.wake)
    }

    /// Empty the workstation Trash (`0x26`; `naprivs & 0x80000040`).
    @discardableResult
    public func emptyTrash() async throws -> ANAStatusCode {
        try await sendStatusRPC(handlerID: ANAOpcodes.emptyTrash, payload: Data([0x00]))
    }

    /// Log out the current user on the workstation (`0x41`; `naprivs & 0x80000020`).
    @discardableResult
    public func logoutUser() async throws -> ANAStatusCode {
        try await sendStatusRPC(handlerID: ANAOpcodes.logoutUser, payload: Data([0x00]))
    }

    /// Open the application called `name` on the workstation (`0x42`, 602 B; `naprivs & 0x80000020`).
    /// The reply is ``ANAStatusCode/badPath`` when the workstation has none with that name.
    @discardableResult
    public func openApplication(_ name: String, path: String? = nil, useExactPath: Bool = false) async throws -> ANAStatusCode {
        let txID = openItemTxID
        openItemTxID &+= 1
        let req = ANAOpenItemRequest(
            applicationName: name,
            path: path ?? name,
            useExactPath: useExactPath,
            transactionID: txID
        )
        let payload = ANAWireCodec.encodeOpenItem(req, maxSize: transport.maxPayloadSize)
        return try await sendStatusRPC(handlerID: ANAOpcodes.openApplication, payload: payload)
    }

    /// Rename the workstation (`0x0C`, 32 B Pascal `Str31`; `naprivs & 0x80000040`).
    @discardableResult
    public func renameComputer(_ newName: String) async throws -> ANAStatusCode {
        try await sendStatusRPC(handlerID: ANAOpcodes.renameWorkstation, payload: ANAWireCodec.encodeRename(newName))
    }

    /// Send a one-way `0x2C` keepalive touch to refresh the 120-second session idle timer.
    public func sendKeepalive() async throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        try await transport.send(ANADatagram(handlerID: ANAOpcodes.keepalive, payload: Data([0x00])))
    }

    /// Measure round-trip latency with authentic `0x2D` → `0x2E` ping echo (`PROC_600.bin` `FUN_10005608`).
    public func ping(sequence: UInt16 = 1) async throws -> Duration {
        let start = ContinuousClock.now
        let payload = ANAWireCodec.encodePingRequest(sequence: sequence, timestampMicroseconds: 0)
        let reply = try await sendDirectRequest(
            ANADatagram(handlerID: ANAOpcodes.pingRequest, payload: payload),
            expectHandlerID: ANAOpcodes.pingReply
        )
        let elapsed = ContinuousClock.now - start
        guard reply.count >= 8 else {
            throw ANAClientError.wireError(.truncatedData(expected: 8, available: reply.count))
        }
        return elapsed
    }

    /// Send a raw `0x29` File Copy control packet and await its `0x0000` status reply.
    @discardableResult
    public func sendFileCopyControl(_ control: ANAFileCopyControl) async throws -> ANAStatusCode {
        let payload = ANAWireCodec.encodeFileCopyControl(control)
        return try await sendStatusRPC(handlerID: ANAOpcodes.fileCopyControl, payload: payload)
    }

    internal var isDisconnecting = false
    internal var isStartingChat = false

    /// Gracefully send `0x7D02` logout (one-way, 0 B payload) and close the transport.
    public func disconnect() async {
        guard !isClosed, !isDisconnecting else { return }
        isDisconnecting = true
        if let shareSession = activeShareScreenSession {
            await shareSession.stop()
        }
        if let chat = activeChatSession {
            activeChatSession = nil
            // Dismiss `Text Chat With Administrator` cleanly before logging out.
            try? await transport.send(
                ANADatagram(
                    handlerID: ANAOpcodes.textChatAdmin,
                    payload: ANAWireCodec.encodeTextChat(.close)
                )
            )
            await chat.handleSessionDisconnected()
        }
        if activeScreenSessionID != 0 || screenStopTask != nil { await waitForInputToArrive() }
        if activeScreenSessionID != 0 {
            let stopPayload = ANAWireCodec.encodeScreenControl(.stop(sessionID: activeScreenSessionID))
            try? await transport.send(ANADatagram(handlerID: ANAOpcodes.screenControl, payload: stopPayload))
        }
        if activeAudioMode != nil {
            let stopAudioPayload = ANAAudioControlPacket.stop().encode()
            try? await transport.send(ANADatagram(handlerID: ANAOpcodes.audioControl, payload: stopAudioPayload))
            activeAudioMode = nil
        }
        try? await transport.send(ANADatagram(handlerID: ANAOpcodes.authLogout, payload: Data()))
        handleTransportClosed(error: ANAClientError.sessionClosed)
        await transport.close()
    }

    /// Send a one-way authenticated datagram without awaiting a reply (used by Text Chat `sub=3`/`sub=4`).
    internal func sendOneWayDatagram(_ datagram: ANADatagram) async throws {
        guard !isClosed, !isDisconnecting else { throw ANAClientError.sessionClosed }
        try await transport.send(datagram)
    }

    /// Unregister `activeChatSession` when the chat ends.
    internal func clearActiveChatSession(ifMatches chat: ANAChatSession) {
        if activeChatSession === chat {
            activeChatSession = nil
        }
    }

    // MARK: - Demultiplexing, Retransmission & Lifecycle

    internal func statusFromBody(_ body: Data) -> ANAStatusCode? {
        guard body.count >= 2 else { return nil }
        return ANAStatusCode(rawValue: Int16(bitPattern: ANAWireCodec.readBE16(body, at: 0)))
    }

    internal func sendStatusRPC(handlerID: UInt16, payload: Data) async throws -> ANAStatusCode {
        let body = try await sendRPC(handlerID: handlerID, payload: payload)
        guard let status = statusFromBody(body) else {
            throw ANAClientError.wireError(.truncatedData(expected: 2, available: body.count))
        }
        guard status == .ok else {
            throw ANAClientError.remoteError(status, "Opcode 0x\(String(handlerID, radix: 16)) failed")
        }
        return status
    }

    /// Sends a command and waits for its reply.
    ///
    /// - Parameter isAnswer: Whether a reply can be the one to this command. Needed where commands with the same opcode
    ///   have different replies, because a reply names only the opcode (`0x0000` envelope).
    internal func sendRPC(
        handlerID: UInt16, payload: Data, isAnswer: @escaping @Sendable (Data) -> Bool = { _ in true }
    ) async throws -> Data {
        do {
            let body = try await sendExpecting(
                ANADatagram(handlerID: handlerID, payload: payload),
                isRPCReply: true,
                key: handlerID,
                isAnswer: isAnswer
            )
            // Every later command would fail the same way, so callers have to see that they must log in again.
            if body.count == 2, statusFromBody(body) == ANAStatusCode.unauthenticated { await endLostSession() }
            return body
        } catch let error as ANAClientError {
            if case .timeout = error, handlerID != ANAOpcodes.getPrivileges { Task { await checkLogin() } }
            throw error
        }
    }

    private func sendDirectRequest(_ datagram: ANADatagram, expectHandlerID: UInt16) async throws -> Data {
        try await sendExpecting(datagram, isRPCReply: false, key: expectHandlerID)
    }

    private func sendExpecting(
        _ datagram: ANADatagram,
        isRPCReply: Bool,
        key: UInt16,
        isAnswer: @escaping @Sendable (Data) -> Bool = { _ in true }
    ) async throws -> Data {
        guard !isClosed, !isDisconnecting else { throw ANAClientError.sessionClosed }
        let timeout = self.requestTimeout
        let xport = self.transport

        // `0x1E` Send Message has no transaction ID, so the workstation shows one dialog per copy it
        // receives. A lost message is reported as a timeout instead of being sent again.
        let mayRetransmit = datagram.handlerID != ANAOpcodes.sendMessage

        let retryTask = Task { [weak self] in
            // Retransmit datagram once halfway through timeout in case of DDP/UDP packet loss.
            try? await Task.sleep(for: timeout / 2)
            guard !Task.isCancelled else { return }
            if mayRetransmit {
                if isRPCReply { await self?.noteRetransmission(opcode: key) }
                guard !Task.isCancelled else { return }
                try? await xport.send(datagram)
            }
            try? await Task.sleep(for: timeout / 2)
            guard !Task.isCancelled else { return }
            await self?.failOldestPending(
                isRPCReply: isRPCReply,
                key: key,
                error: ANAClientError.timeout("opcode 0x\(String(datagram.handlerID, radix: 16))")
            )
        }
        defer { retryTask.cancel() }

        return try await withCheckedThrowingContinuation { cont in
            if self.isClosed {
                cont.resume(throwing: ANAClientError.sessionClosed)
                return
            }
            if isRPCReply {
                self.pendingRPCs[key, default: []].append(PendingRPC(continuation: cont, isAnswer: isAnswer))
            } else {
                self.pendingDirect[key, default: []].append(cont)
            }
            Task { [weak self] in
                do {
                    try await xport.send(datagram)
                } catch {
                    await self?.failOldestPending(isRPCReply: isRPCReply, key: key, error: error)
                }
            }
        }
    }

    /// Records that the pending `opcode` request is being sent a second time.
    private func noteRetransmission(opcode: UInt16) {
        if pendingRPCs[opcode]?.isEmpty == false {
            retransmittedRPCs.insert(opcode)
        }
    }

    private func failOldestPending(isRPCReply: Bool, key: UInt16, error: any Error) {
        if isRPCReply {
            retransmittedRPCs.remove(key)
            if var list = pendingRPCs[key], !list.isEmpty {
                let first = list.removeFirst()
                if list.isEmpty { pendingRPCs.removeValue(forKey: key) } else { pendingRPCs[key] = list }
                first.continuation.resume(throwing: error)
            }
        } else {
            if var list = pendingDirect[key], !list.isEmpty {
                let first = list.removeFirst()
                if list.isEmpty { pendingDirect.removeValue(forKey: key) } else { pendingDirect[key] = list }
                first.resume(throwing: error)
            }
        }
    }

    internal static let logger = Logger(label: "com.codebutler.aftertalk.ana.client")

    private func dispatchIncoming(_ datagram: ANADatagram) {
        Self.logger.trace("RX ANA handler=0x\(String(datagram.handlerID, radix: 16)) len=\(datagram.payload.count)")
        // 1. Synchronous RPC reply channel (`handlerID == 0x0000`).
        if datagram.handlerID == ANAOpcodes.rpcReply {
            guard let rpc = try? ANAWireCodec.decodeRPCReply(datagram.payload) else { return }
            if let deadline = duplicateReplyDeadlines.removeValue(forKey: rpc.echoedOpcode),
               ContinuousClock.now < deadline {
                // Second answer to a retransmitted request that already completed. If the duplicate was
                // in fact lost and this answers a new call, that call's own retransmission recovers.
                return
            }
            guard var list = pendingRPCs[rpc.echoedOpcode],
                  let index = list.firstIndex(where: { $0.isAnswer(rpc.body) }) else { return }
            if retransmittedRPCs.remove(rpc.echoedOpcode) != nil {
                duplicateReplyDeadlines[rpc.echoedOpcode] = ContinuousClock.now.advanced(by: requestTimeout / 2)
            }
            let answered = list.remove(at: index)
            pendingRPCs[rpc.echoedOpcode] = list.isEmpty ? nil : list
            answered.continuation.resume(returning: rpc.body)
            return
        }

        // 2. Direct-opcode request/reply waiters (`0x01` status, `0x2E` ping reply, etc.).
        if var list = pendingDirect[datagram.handlerID], !list.isEmpty {
            let cont = list.removeFirst()
            if list.isEmpty {
                pendingDirect.removeValue(forKey: datagram.handlerID)
            } else {
                pendingDirect[datagram.handlerID] = list
            }
            cont.resume(returning: datagram.payload)
            return
        }

        // Reports. The workstation repeats one until it gets `0x0000 [echoed opcode][0x00]`, the
        // 3-byte reply that Network Assistant 4.0 sends.
        if datagram.handlerID == ANAOpcodes.systemInfoReportReply || datagram.handlerID == ANAOpcodes.hardDiskReportReply {
            let reply = ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: datagram.handlerID, body: Data([0]))
            let xport = self.transport
            Task {
                // Hand over the report only after this, or the caller could log out and quit before the reply is sent.
                // The workstation would then wait for it and refuse `0x23 sub=1` with `0x1D` in the meantime
                // (`docs/reverse-engineering/01-ana-ard.md` §5.1).
                try? await xport.send(reply)
                receivedReports[datagram.handlerID] = datagram.payload
            }
            return
        }

        // 3. Incoming Ping probe (`0x2D` -> echo exact payload on `0x2E`; `ARD Agent`
        // `Handler_0x2d @ 0x0001e190`, `PROC_600.bin @ 0x10005200`). Classic ANA 4.0.3
        // sends three `0x2D` probes immediately after `0x23 sub=1` to verify liveness
        // and link speed before streaming `0x03` screen frames!
        if datagram.handlerID == ANAOpcodes.pingRequest {
            let reply = ANADatagram(handlerID: ANAOpcodes.pingReply, payload: datagram.payload)
            let xport = self.transport
            Task { try? await xport.send(reply) }
            return
        }

        // 4. Screen-sharing data stream (`0x03`) with automatic `0x05` selective-repeat ARQ.
        if datagram.handlerID == ANAOpcodes.screenData {
            handleIncomingScreenData(datagram.payload)
            return
        }
        // 5. Inbound Share Screen ARQ (`0x05`), ready/error (`0x04`), and unsolicited control (`0x23`, e.g. `sub=7` leave).
        if datagram.handlerID == ANAOpcodes.screenARQ {
            handleIncomingShareScreenARQ(datagram.payload)
            return
        }
        if datagram.handlerID == ANAOpcodes.screenControl {
            if handleIncomingObserveControl(datagram.payload) { return }
            handleIncomingShareScreenControl(datagram.payload)
            return
        }
        if datagram.handlerID == ANAOpcodes.screenError {
            handleIncomingShareScreenError(datagram.payload)
            return
        }

        // 6. File Transfer ACK/NACK (`0x02`) & Copy Items Progress (`0x2B`).
        if datagram.handlerID == ANAOpcodes.fileTransferAck {
            handleIncomingFileTransferAck(datagram.payload)
            return
        }
        if datagram.handlerID == ANAOpcodes.fileCopyProgress {
            handleIncomingFileCopyProgress(datagram.payload)
            return
        }

        // 7. Audio Announce / Talk data stream (`0x33`; Classic `PROc 1001` `FUN_00004bf2` / `FUN_00005cee`).
        if datagram.handlerID == ANAOpcodes.audioData {
            handleIncomingAudioData(datagram.payload)
            return
        }

        // 8. Real-time Text Chat packets from workstation (`0x0036`; `FUN_0000ec88`).
        if datagram.handlerID == ANAOpcodes.textChatClient {
            guard let chat = activeChatSession else { return }
            guard let packet = try? ANAWireCodec.decodeTextChat(datagram.payload) else {
                Self.logger.warning("Failed to decode 0x36 text chat packet (len=\(datagram.payload.count))")
                return
            }
            chat.enqueueIncomingPacket(packet)
            return
        }
    }

    private func handleTransportClosed(error: any Error) {
        guard !isClosed else { return }
        isClosed = true
        readerTask?.cancel()
        readerTask = nil
        upkeepTask?.cancel()
        upkeepTask = nil

        let rpcs = pendingRPCs
        pendingRPCs.removeAll()
        for (_, list) in rpcs {
            for pending in list { pending.continuation.resume(throwing: error) }
        }
        let directs = pendingDirect
        pendingDirect.removeAll()
        for (_, list) in directs {
            for cont in list { cont.resume(throwing: error) }
        }

        screenStreamContinuation?.finish()
        screenStreamContinuation = nil
        if let share = activeShareScreenSession {
            activeShareScreenSession = nil
            Task { await share.handleSessionDisconnected() }
        }
        fileTransferAckWaiter?.resume(returning: nil)
        fileTransferAckWaiter = nil
        fileTransferAckQueue.removeAll()
        fileCopyProgressContinuation?.finish()
        fileCopyProgressContinuation = nil
        audioStreamContinuation?.finish()
        audioStreamContinuation = nil
        activeAudioMode = nil

        if let chat = activeChatSession {
            activeChatSession = nil
            Task { await chat.handleSessionDisconnected() }
        }
    }
}
