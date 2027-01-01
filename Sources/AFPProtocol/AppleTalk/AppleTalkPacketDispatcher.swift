#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore
import Logging
import Utilities

/// Parsed incoming packet with optional ATP header
public struct IncomingPacket: Sendable {
    public let datagram: AppleTalkDatagram
    public let atpHeader: ATPHeader?
}

/// Result from a background packet handler
public enum PacketHandlerResult: Sendable {
    case consumed
    case ignored
}

/// Protocol for background packet handlers (AEP, Tickle, CloseSession)
public protocol BackgroundPacketHandler: Sendable {
    func handle(_ packet: IncomingPacket, using dispatcher: AppleTalkPacketDispatcher) async -> PacketHandlerResult
}

/// WriteContinue request info for the Write flow
public struct WriteContinueRequest: Sendable {
    public let transactionID: UInt16
    public let bufferSize: Int
    public let destination: AppleTalkAddress
    /// The ATP request bitmap: which response packets the server will accept.
    public let bitmap: UInt8
}

/// Central packet dispatcher that owns the read loop and dispatches to handlers
public actor AppleTalkPacketDispatcher {
    private let logger = Logger(label: "com.codebutler.aftertalk.dispatch")
    private let io: any AppleTalkDatagramIO
    public let sourceSocket: UInt8
    public private(set) var localNetwork: UInt16 = 0
    public private(set) var localNode: UInt8 = 0
    public private(set) var serverNode: UInt8 = 0
    public private(set) var sessionID: UInt8 = 0

    private var backgroundHandlers: [any BackgroundPacketHandler] = []

    /// The requester's transaction control blocks (Inside AppleTalk 9-22):
    /// one per transaction we sent and still expect a response to, created
    /// BEFORE the request goes out (the response may beat the waiter here).
    /// A response with no matching transaction is ignored.
    private struct PendingTransaction {
        var assembler: ATPResponseAssembler
        /// The hardware address the first accepted packet came from.
        var linkSource: [UInt8]?
        /// Complete, not yet taken by a waiter.
        var completed: ATPResponse?
        /// A packet carried STS: the requester must send the TReq again now.
        var resendRequested = false
    }
    private var transactions: [UInt16: PendingTransaction] = [:]
    private var responseWaiters: [UInt16: CheckedContinuation<ATPWaitResult, Never>] = [:]
    private var waiterTokens: [UInt16: UInt64] = [:]
    private var waiterTimeouts: [UInt16: Double] = [:]
    private var nextWaiterToken: UInt64 = 0
    private var timeoutTasks: [UInt16: Task<Void, Never>] = [:]

    /// Transactions the requester gave up on whose response may still come
    /// (an OpenSess whose reply may have opened a session): a late complete
    /// response goes to the handler once, until the window ends.
    private struct AbandonedTransaction {
        var transaction: PendingTransaction
        let until: ContinuousClock.Instant
        let handler: @Sendable (ATPResponse) async -> Void
    }
    private var abandoned: [UInt16: AbandonedTransaction] = [:]
    /// Late-response handlers still running (they count as outstanding).
    private var lateHandlersRunning = 0

    // For Write flow: AsyncStream continuations for event-driven WriteContinue delivery
    private var writeContinueContinuations: [UInt32: AsyncStream<WriteContinueRequest>.Continuation] = [:]
    private(set) var writeContinueEnabled = false
    private var expectedWriteSequence: UInt16 = 0

    private var isRunning = false
    private var readTask: Task<Void, Never>?

    /// When a datagram last arrived from the server's node (ASP session
    /// maintenance: any packet on the session restarts the timer).
    public private(set) var lastHeardFromServer = ContinuousClock.now

    /// Refresh the ASP session maintenance idle timer (called when a valid inbound
    /// server `SPTickle` arrives; *Inside AppleTalk, 2nd Ed.* Ch. 11 p. 11-35;
    /// System 7.6.1 `.XPP` `DRVR:40` `0xaa0..0xae2`).
    public func refreshLastHeardFromServer() {
        lastHeardFromServer = .now
    }
    /// Called once when the server closes our session (CloseSess to the WSS).
    private var peerCloseHandler: (@Sendable () -> Void)?

    /// Waits out one ATP retry timer (*Inside AppleTalk, 2nd Ed.* Ch. 9). Throws when cancelled,
    /// which is how a partial `TResp` or a completed transaction stops a running timer.
    typealias RetryTimerSleep = @Sendable (_ nanoseconds: UInt64) async throws -> Void
    private let retryTimerSleep: RetryTimerSleep

    public init(io: any AppleTalkDatagramIO, sourceSocket: UInt8) {
        self.init(io: io, sourceSocket: sourceSocket, retryTimerSleep: { try await Task.sleep(nanoseconds: $0) })
    }

    /// Lets tests control the ATP retry timer, so that they do not depend on real time.
    init(io: any AppleTalkDatagramIO, sourceSocket: UInt8, retryTimerSleep: @escaping RetryTimerSleep) {
        self.io = io
        self.sourceSocket = sourceSocket
        self.retryTimerSleep = retryTimerSleep
    }

    public func setLocalNode(_ node: UInt8) {
        localNode = node
    }

    public func setLocalAddress(network: UInt16, node: UInt8) {
        localNetwork = network
        localNode = node
    }

    /// The server's network, when known (0 matches any).
    public private(set) var serverNetwork: UInt16 = 0
    /// The server session socket (SSS) learned at OpenSess. Session-scoped
    /// requests (CloseSess, Tickle, Attention, WriteContinue) are accepted
    /// only from it: their session ID is one guessable byte.
    public private(set) var serverSessionSocket: AppleTalkAddress?

    public func setServer(_ address: AppleTalkAddress) {
        serverNode = address.node
        serverNetwork = address.network
    }

    public func setServerSessionSocket(_ address: AppleTalkAddress) {
        serverSessionSocket = address
        serverNode = address.node
        serverNetwork = address.network
    }

    /// From the server's node (any of its sockets: the SLS answers
    /// GetStatus/OpenSess/Tickle, the SSS answers commands).
    ///
    /// Node 0 and network 0 mean "unknown" and match: a transport that only
    /// sees short DDP headers (LocalTalk-style) has no source node. On an
    /// AppleTalkNode socket such datagrams never arrive from the wire.
    public func isFromServerNode(_ datagram: AppleTalkDatagram) -> Bool {
        (datagram.sourceNode == 0 || datagram.sourceNode == serverNode)
            && (serverNetwork == 0 || datagram.sourceNet == 0 || datagram.sourceNet == serverNetwork)
    }

    /// From the server session socket of our open session (node and
    /// network 0 match, as in `isFromServerNode`).
    public func isFromServerSessionSocket(_ datagram: AppleTalkDatagram) -> Bool {
        guard let sss = serverSessionSocket else { return false }
        return (datagram.sourceNode == 0 || datagram.sourceNode == sss.node) && datagram.sourceSocket == sss.socket
            && (sss.network == 0 || datagram.sourceNet == 0 || datagram.sourceNet == sss.network)
    }

    public func setSessionID(_ id: UInt8) {
        sessionID = id
    }

    /// Where datagrams to the server go (nil: unbound, every datagram
    /// counts). Once bound, a datagram claiming the server's node is
    /// accepted only from there.
    public private(set) var serverLink: AppleTalkLinkTarget?
    /// Datagrams dropped for claiming the server's node from another
    /// hardware address.
    public private(set) var foreignServerLinkDrops = 0
    /// Abandoned transactions kept at once for a late response.
    static let maxAssemblers = 16
    /// Transactions with a control block (in progress or abandoned).
    var assemblerCount: Int { transactions.count + abandoned.count }

    /// Bind to the hardware address requests to the server are sent to.
    /// Responses cached before the binding are discarded.
    public func bindServerLink(_ target: AppleTalkLinkTarget) {
        serverLink = target
        for tid in Array(transactions.keys) {
            transactions[tid]?.assembler.reset()
            transactions[tid]?.completed = nil
            transactions[tid]?.linkSource = nil
        }
        abandoned.removeAll()
    }

    /// Whether a datagram claiming the server's node came from where the
    /// server is bound.
    private func isFromBoundServerLink(_ datagram: AppleTalkDatagram) -> Bool {
        switch serverLink {
        case nil: return true
        case .local: return datagram.linkSource == nil
        case .hardware(let mac): return datagram.linkSource == mac
        case .unresolved: return false
        }
    }

    // MARK: - Attention

    /// Called once per ASP Attention our session's server sends (its 2-byte
    /// AFP attention code), however often the ALO request is retransmitted.
    private var attentionHandlers: [@Sendable (UInt16) -> Void] = []
    /// Attentions recently reported, by transaction ID: a retransmission
    /// (same TID within `attentionWindow`) is answered again, reported once.
    private var recentAttentions: [(transactionID: UInt16, at: ContinuousClock.Instant)] = []
    static let attentionWindow: Duration = .seconds(10)
    static let maxRecentAttentions = 16

    /// Register a listener for deduplicated ASP `SPAttention` (`SPFunction = 8`) codes.
    /// Per *Inside AppleTalk, 2nd Ed.* Ch. 11 (pp. 11-35–36, Fig. 11-15), ASP delivers `SPAttention`
    /// over ATP At-Least-Once (`XO = 0`); `AttentionHandler` replies to every received packet while
    /// this dispatcher invokes registered listeners once per ATP transaction ID within `attentionWindow`.
    public func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) {
        attentionHandlers.append(handler)
    }

    /// Record an ASP `SPAttention` for our open session (already acknowledged with an ATP
    /// `AttentionReply` `TResp` carrying `userBytes = 0x00000000`) and fan out to listeners
    /// if its ATP transaction ID has not been seen within `attentionWindow`.
    /// Returns `true` when the attention is new and was dispatched.
    @discardableResult
    public func attentionArrived(transactionID: UInt16, code: UInt16) -> Bool {
        let now = ContinuousClock.now
        // Prune expired TIDs outside the 10-second ALO retransmission window
        recentAttentions.removeAll { now - $0.at > Self.attentionWindow }
        if recentAttentions.contains(where: { $0.transactionID == transactionID }) { return false }
        if recentAttentions.count >= Self.maxRecentAttentions { recentAttentions.removeFirst() }
        recentAttentions.append((transactionID, now))
        for handler in attentionHandlers {
            handler(code)
        }
        return true
    }

    public func onPeerClose(_ handler: @escaping @Sendable () -> Void) {
        peerCloseHandler = handler
    }

    /// The server sent CloseSess for our session.
    public func peerClosedSession() {
        let handler = peerCloseHandler
        peerCloseHandler = nil
        handler?()
    }

    public func registerBackgroundHandler(_ handler: any BackgroundPacketHandler) {
        backgroundHandlers.append(handler)
    }

    private var runGeneration: UInt64 = 0

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        runGeneration &+= 1
        let gen = runGeneration
        readTask = Task { await runLoop(generation: gen) }
        logger.info("PacketDispatcher started")
    }

    public func stop() {
        runGeneration &+= 1
        isRunning = false
        readTask?.cancel()
        readTask = nil
        // Cancel all timeout tasks
        for (_, task) in timeoutTasks {
            task.cancel()
        }
        timeoutTasks.removeAll()
        // Cancel all pending waiters
        for (_, continuation) in responseWaiters {
            continuation.resume(returning: .timedOut)
        }
        responseWaiters.removeAll()
        transactions.removeAll()
        abandoned.removeAll()
        // Finish all WriteContinue streams
        for (_, continuation) in writeContinueContinuations {
            continuation.finish()
        }
        writeContinueContinuations.removeAll()
        logger.info("PacketDispatcher stopped")
    }

    /// Send a DDP packet
    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        try await io.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        )
    }

    /// Nothing answered a transaction sent to `destination`: let the IO
    /// verify its address mapping before the retry.
    public func deliveryFailed(to destination: AppleTalkAddress) async {
        await (io as? any AppleTalkDeliveryFeedback)?.deliveryFailed(to: destination)
    }

    // MARK: - Transactions

    /// Expect the response to a request about to be sent with `bitmap`.
    public func beginTransaction(_ transactionID: UInt16, bitmap: UInt8) {
        transactions[transactionID] = PendingTransaction(assembler: ATPResponseAssembler(requestBitmap: bitmap))
        abandoned.removeValue(forKey: transactionID)
    }

    /// Stop expecting a response (a waiter still parked gets `.timedOut`).
    public func endTransaction(_ transactionID: UInt16) {
        transactions.removeValue(forKey: transactionID)
        cancelTimeout(for: transactionID)
        responseWaiters.removeValue(forKey: transactionID)?.resume(returning: .timedOut)
    }

    /// The packets the transaction still wants (what a retry asks for).
    public func missingBitmap(for transactionID: UInt16) -> UInt8? {
        transactions[transactionID]?.assembler.missingBitmap
    }

    /// Whether a response to `transactionID` can still arrive. False once the
    /// transaction ended or the dispatcher stopped.
    public func isTransactionPending(_ transactionID: UInt16) -> Bool {
        transactions[transactionID] != nil
    }

    /// Wait for the transaction's response, a request to resend (STS), or
    /// the timeout. The transaction stays registered after a timeout or a
    /// resend request (the requester retries it); a delivered response
    /// ends it.
    public func waitForTransaction(_ transactionID: UInt16, timeoutSeconds: Double) async -> ATPWaitResult {
        guard var transaction = transactions[transactionID] else { return .timedOut }
        if let response = transaction.completed {
            transactions.removeValue(forKey: transactionID)
            return .response(response)
        }
        if transaction.resendRequested {
            transaction.resendRequested = false
            transactions[transactionID] = transaction
            return .resendRequested
        }
        return await withCheckedContinuation { continuation in
            responseWaiters[transactionID] = continuation
            armTimeout(for: transactionID, timeoutSeconds: timeoutSeconds)
        }
    }

    /// Wait once for the response to a transaction begun with
    /// `beginTransaction`; the transaction ends either way. Each expected
    /// partial `TResp` resets the active timeout per Classic `.ATP` (`DRVR:10`,
    /// `0xf04`) and `OTLib$atp` (`CD25:25`, `FUN_10001cb8`).
    public func waitForResponse(transactionID: UInt16, timeoutSeconds: Double) async -> ATPResponse? {
        while true {
            switch await waitForTransaction(transactionID, timeoutSeconds: timeoutSeconds) {
            case .response(let response): return response
            case .resendRequested: continue  // nothing here can resend; keep waiting
            case .timedOut: break
            }
            break
        }
        endTransaction(transactionID)
        return nil
    }

    /// Give up on a transaction, but hand its response to `handler` if it
    /// still completes within `window` (once). Bounded: the oldest is
    /// dropped past `maxAssemblers`.
    public func abandonTransaction(
        _ transactionID: UInt16, window: Duration, onLateResponse handler: @escaping @Sendable (ATPResponse) async -> Void
    ) {
        cancelTimeout(for: transactionID)
        responseWaiters.removeValue(forKey: transactionID)?.resume(returning: .timedOut)
        guard let transaction = transactions.removeValue(forKey: transactionID) else { return }
        if let response = transaction.completed {
            // Completed after the last wait gave up.
            runLateHandler(handler, response)
            return
        }
        pruneAbandoned()
        if abandoned.count >= Self.maxAssemblers,
           let oldest = abandoned.min(by: { $0.value.until < $1.value.until })?.key {
            abandoned.removeValue(forKey: oldest)
        }
        abandoned[transactionID] = AbandonedTransaction(transaction: transaction, until: .now + window, handler: handler)
    }

    /// Whether any abandoned transaction may still be answered, or a late
    /// response's handler is still running.
    public var hasAbandonedTransactions: Bool {
        pruneAbandoned()
        return !abandoned.isEmpty || lateHandlersRunning > 0
    }

    /// Run a late-response handler, counted until it returns.
    private func runLateHandler(_ handler: @escaping @Sendable (ATPResponse) async -> Void, _ response: ATPResponse) {
        lateHandlersRunning += 1
        Task { [weak self] in
            await handler(response)
            await self?.lateHandlerFinished()
        }
    }

    private func lateHandlerFinished() { lateHandlersRunning -= 1 }

    private func pruneAbandoned() {
        let now = ContinuousClock.now
        abandoned = abandoned.filter { $0.value.until > now }
    }

    /// Arm (or restart) the active retry timer for `transactionID`.
    ///
    /// Called both when a waiter begins and whenever an expected partial `TResp` arrives
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 9 p. 9-23; Classic `.ATP` `DRVR:10` `0xf04`;
    /// Open Transport 1.1.2 `OTLib$atp` `CD25:25` `FUN_10001cb8`).
    private func armTimeout(for transactionID: UInt16, timeoutSeconds: Double) {
        if let existing = timeoutTasks.removeValue(forKey: transactionID) {
            existing.cancel()
        }
        nextWaiterToken &+= 1
        let token = nextWaiterToken
        waiterTokens[transactionID] = token
        waiterTimeouts[transactionID] = timeoutSeconds
        let clampedNanos = UInt64(max(0.0, timeoutSeconds) * 1_000_000_000)
        timeoutTasks[transactionID] = Task { [weak self, retryTimerSleep] in
            do {
                try await retryTimerSleep(clampedNanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.timeoutResponse(transactionID: transactionID, token: token)
        }
    }

    private func timeoutResponse(transactionID: UInt16, token: UInt64) {
        guard waiterTokens[transactionID] == token else { return }
        waiterTokens.removeValue(forKey: transactionID)
        waiterTimeouts.removeValue(forKey: transactionID)
        timeoutTasks.removeValue(forKey: transactionID)
        if let cont = responseWaiters.removeValue(forKey: transactionID) {
            cont.resume(returning: .timedOut)
        }
    }

    private func cancelTimeout(for transactionID: UInt16) {
        waiterTokens.removeValue(forKey: transactionID)
        waiterTimeouts.removeValue(forKey: transactionID)
        if let task = timeoutTasks.removeValue(forKey: transactionID) {
            task.cancel()
        }
    }

    // MARK: - Write Flow Support

    /// Get an AsyncStream that yields WriteContinue requests as they arrive.
    /// Call this before sending the write command.
    public func writeContinueStream(sequence: UInt16) -> AsyncStream<WriteContinueRequest> {
        writeContinueEnabled = true
        expectedWriteSequence = sequence
        let key = WriteKeyGenerator.makeKey(sessionID: sessionID, sequence: sequence)

        return AsyncStream { continuation in
            self.writeContinueContinuations[key] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.cleanupWriteContinuation(key: key) }
            }
        }
    }

    /// Clean up WriteContinue stream when done. The next write may have begun by then: this call comes from a task of
    /// its own, and actors run the jobs that wait for them by priority.
    public func endWriteCapture(sequence: UInt16) {
        if expectedWriteSequence == sequence { writeContinueEnabled = false }
        let key = WriteKeyGenerator.makeKey(sessionID: sessionID, sequence: sequence)
        if let continuation = writeContinueContinuations.removeValue(forKey: key) {
            continuation.finish()
        }
    }

    private func cleanupWriteContinuation(key: UInt32) {
        writeContinueContinuations.removeValue(forKey: key)
    }

    // MARK: - Private

    private func runLoop(generation: UInt64) async {
        while isRunning && runGeneration == generation && !Task.isCancelled {
            do {
                // readDDP blocks up to 1ms in BPF, no additional sleep needed
                if let datagram = try await io.readDDP() {
                    guard isRunning && runGeneration == generation else { break }
                    await dispatch(datagram)
                }
                // No sleep - BPF timeout provides natural pacing (returns nil on timeout)
            } catch {
                // BPF errors are permanent - device closed, read failed, etc.
                // Exit the loop instead of sleeping and retrying forever
                if !Task.isCancelled && runGeneration == generation {
                    logger.error("read error (stopping dispatcher): \(error)")
                }
                if runGeneration == generation {
                    isRunning = false
                }
                break
            }
        }
        // Only clean up shared state if this generation is still the active runLoop.
        guard runGeneration == generation else { return }
        // Clean shutdown: cancel all pending waiters
        for (_, continuation) in responseWaiters {
            continuation.resume(returning: .timedOut)
        }
        responseWaiters.removeAll()
        transactions.removeAll()
        abandoned.removeAll()
        // Finish all WriteContinue streams
        for (_, continuation) in writeContinueContinuations {
            continuation.finish()
        }
        writeContinueContinuations.removeAll()
    }

    private func dispatch(_ datagram: AppleTalkDatagram) async {
        // Filter out self-echoed packets (same network & node; never drop a remote network sharing our node ID)
        if AppleTalkPacketFilter.isSelfEcho(datagram: datagram, localNode: localNode)
            && (localNetwork == 0 || datagram.sourceNet == 0 || datagram.sourceNet == localNetwork) {
            return
        }

        // Once the session is bound to the server's hardware address, a
        // datagram claiming the server's node from any other hardware
        // address is dropped: it neither answers a request nor keeps the
        // session alive.
        if isFromServerNode(datagram), !isFromBoundServerLink(datagram) {
            foreignServerLinkDrops += 1
            logger.warning("Dropped a datagram claiming the server's node from another hardware address")
            return
        }

        // Only the server's own datagrams keep the session alive; a third
        // station cannot extend it.
        if isFromServerNode(datagram) {
            lastHeardFromServer = .now
        }

        let atpHeader = parseATPHeader(datagram)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)

        // Log the packet
        let ddpTypeName = DDPHelper.protocolTypeName(datagram.protocolType)
        logger.debug("RX: DDP type=\(datagram.protocolType)(\(ddpTypeName)) src=\(datagram.sourceNode):\(datagram.sourceSocket) dst=\(datagram.destinationNode):\(datagram.destinationSocket) len=\(datagram.payload.count)")

        if let header = atpHeader {
            let ctrlType = DDPHelper.atpControlName(header.control)
            logger.trace("  ATP: ctrl=0x\(header.control.hex(2))(\(ctrlType)) TID=0x\(header.transactionID.hex(4)) ub=0x\(header.userBytes.hex(8))")
        }

        // Try background handlers first
        for handler in backgroundHandlers {
            if await handler.handle(packet, using: self) == .consumed {
                return
            }
        }

        // Check if this is an ATP response we're waiting for. Our
        // transactions all go to the server's node, so a response from any
        // other node is not ours, whatever its TID.
        if let header = atpHeader {
            if ATPPacketBuilder.functionType(from: header.control) == .response, !isFromServerNode(datagram) {
                logger.debug("  ATP response from a node that is not our server: ignored")
                return
            }
            guard ATPPacketBuilder.functionType(from: header.control) == .response else {
                // Requests and releases: WriteContinue handling or unhandled packet logging
                return handleNonResponse(header: header, datagram: datagram)
            }
            handleResponse(header: header, datagram: datagram)
        }
    }

    /// A TResp from the server's node: the requester's ATP state model
    /// (Inside AppleTalk 9-23, "TResp packet received").
    private func handleResponse(header: ATPHeader, datagram: AppleTalkDatagram) {
        let tid = header.transactionID
        let seq = header.bitmapOrSeq
        let hasEOM = ATPPacketBuilder.isEndOfMessage(header.control)
        let hasSTS = header.control & ATPPacketBuilder.sendTransmissionStatusBit != 0
        logger.trace("  TResp: TID=0x\(tid.hex(4)) seq=\(seq) EOM=\(hasEOM) STS=\(hasSTS) payloadSize=\(header.payload.count)")

        if var late = abandoned[tid] {
            guard late.until > .now else { abandoned.removeValue(forKey: tid); return }
            guard late.transaction.assembler.receive(sequence: seq, userBytes: header.userBytes, data: header.payload, isEOM: hasEOM) == .complete else {
                abandoned[tid] = late
                return
            }
            abandoned.removeValue(forKey: tid)
            logger.debug("  -> late response to abandoned TID=0x\(tid.hex(4))")
            runLateHandler(late.handler, Self.response(late.transaction, header: header, datagram: datagram))
            return
        }

        // No matching transaction: not ours (or already complete). Ignore.
        guard var transaction = transactions[tid], transaction.completed == nil else {
            logger.trace("  -> no transaction waiting for TID=0x\(tid.hex(4)): ignored")
            return
        }
        let progress = transaction.assembler.receive(sequence: seq, userBytes: header.userBytes, data: header.payload, isEOM: hasEOM)
        if progress != .ignored, transaction.linkSource == nil { transaction.linkSource = datagram.linkSource }
        switch progress {
        case .ignored:
            logger.trace("  -> seq \(seq) not expected (bitmap 0x\(transaction.assembler.missingBitmap.hex(2))): ignored")
        case .pending:
            logger.trace("  -> stored seq \(seq), still wanted 0x\(transaction.assembler.missingBitmap.hex(2))")
            // Classic .ATP (DRVR:10, 0xf04) & OTLib$atp (CD25:25, FUN_10001cb8):
            // reset the request retry timer when an expected partial TResp arrives.
            if !hasSTS, responseWaiters[tid] != nil, let activeTimeout = waiterTimeouts[tid] {
                armTimeout(for: tid, timeoutSeconds: activeTimeout)
            }
        case .complete:
            let response = Self.response(transaction, header: header, datagram: datagram)
            logger.trace("  -> complete: \(transaction.assembler.packetCount) packets, \(response.payload.count) bytes")
            if let continuation = responseWaiters.removeValue(forKey: tid) {
                cancelTimeout(for: tid)
                transactions.removeValue(forKey: tid)
                continuation.resume(returning: .response(response))
            } else {
                transaction.completed = response
                transactions[tid] = transaction
            }
            return
        }
        // Incomplete: STS asks for the TReq again at once.
        if hasSTS {
            if let continuation = responseWaiters.removeValue(forKey: tid) {
                cancelTimeout(for: tid)
                transactions[tid] = transaction
                continuation.resume(returning: .resendRequested)
                return
            }
            transaction.resendRequested = true
        }
        transactions[tid] = transaction
    }

    private static func response(_ transaction: PendingTransaction, header: ATPHeader, datagram: AppleTalkDatagram) -> ATPResponse {
        // Record the responder's actual ATP source address so XO `TRel` packets target
        // `TResp.source` per Inside AppleTalk, 2nd Ed., Ch. 9 p. 9-23 Step 7.
        let responderAddress = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )
        return ATPResponse(
            userBytes: transaction.assembler.userBytes ?? header.userBytes,
            payload: transaction.assembler.payload,
            source: responderAddress,
            linkSource: transaction.linkSource ?? datagram.linkSource
        )
    }

    /// Handle non-response ATP packets (requests and releases)
    /// This includes WriteContinue handling and unhandled packet logging
    private func handleNonResponse(header: ATPHeader, datagram: AppleTalkDatagram) {
        // Check if this is a WriteContinue request we should capture
        // Use WriteContinuePacketMatcher for parsing (no code duplication)
        if ATPPacketBuilder.functionType(from: header.control) == .request {
            // Log WriteContinue matching details
            if let parsed = WriteContinuePacketMatcher.parseRequest(userBytes: header.userBytes, payload: header.payload) {
                logger.debug("  WriteContinue RX: from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket) TID=0x\(header.transactionID.hex(4)) bufSize=\(parsed.bufferSize)")
                logger.debug("    ctrl=0x\(header.control.hex(2)) bitmap=0x\(header.bitmapOrSeq.hex(2)) userBytes=0x\(header.userBytes.hex(8))")
                logger.trace("    enabled=\(writeContinueEnabled) reqSess=\(parsed.sessionID) ourSess=\(sessionID) reqSeq=\(parsed.sequence) expectedSeq=\(expectedWriteSequence)")

                if writeContinueEnabled,
                   // The server's node, not a socket: ASP fixes where a
                   // WriteContinue goes (the WSS), not which socket it
                   // leaves from, and a too-strict check would hang writes.
                   isFromServerNode(datagram),
                   parsed.sessionID == sessionID,
                   parsed.sequence == expectedWriteSequence {
                    // Queue this WriteContinue request
                    let destNode = datagram.sourceNode != 0 ? datagram.sourceNode : serverNode
                    let destination = AppleTalkAddress(
                        network: datagram.sourceNet,
                        node: destNode,
                        socket: datagram.sourceSocket
                    )

                    let request = WriteContinueRequest(
                        transactionID: header.transactionID,
                        bufferSize: parsed.bufferSize,
                        destination: destination,
                        bitmap: header.bitmapOrSeq
                    )

                    // Yield to the continuation immediately (event-driven, no queue)
                    let key = WriteKeyGenerator.makeKey(sessionID: sessionID, sequence: parsed.sequence)
                    if let continuation = writeContinueContinuations[key] {
                        continuation.yield(request)
                        logger.trace("  -> Yielded WriteContinue TID=0x\(header.transactionID.hex(4)) bufSize=\(parsed.bufferSize)")
                    } else {
                        logger.warning("  -> WriteContinue arrived but no listener for key \(key)")
                    }
                    return
                }
            }
        }

        // Log unhandled packets
        let function = UInt8(header.userBytes >> 24)
        let aspFuncName = DDPHelper.aspFunctionName(function)
        logger.trace("  ASP: func=\(function)(\(aspFuncName)) - not handled")
    }

    private func parseATPHeader(_ datagram: AppleTalkDatagram) -> ATPHeader? {
        guard datagram.protocolType == DDPConstants.protocolATP else {
            return nil
        }
        return ATPHeader(data: datagram.payload)
    }
}
