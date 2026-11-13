#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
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
    private let io: AppleTalkDatagramIO
    public let sourceSocket: UInt8
    public private(set) var localNode: UInt8 = 0
    public private(set) var serverNode: UInt8 = 0
    public private(set) var sessionID: UInt8 = 0

    private var backgroundHandlers: [any BackgroundPacketHandler] = []
    private var responseWaiters: [UInt16: CheckedContinuation<ATPResponse?, Never>] = [:]
    private var timeoutTasks: [UInt16: Task<Void, Never>] = [:]
    private var earlyResponses: [UInt16: ATPResponse] = [:]

    // Multi-packet response assembly using ATPResponseAssembler (no code duplication)
    // Key: transactionID, Value: (userBytes, assembler)
    private var responseAssemblers: [UInt16: (userBytes: UInt32, assembler: ATPResponseAssembler)] = [:]

    // For Write flow: AsyncStream continuations for event-driven WriteContinue delivery
    private var writeContinueContinuations: [UInt32: AsyncStream<WriteContinueRequest>.Continuation] = [:]
    private var writeContinueEnabled = false
    private var expectedWriteSequence: UInt16 = 0

    private var isRunning = false
    private var readTask: Task<Void, Never>?

    /// When a datagram last arrived from the server's node (ASP session
    /// maintenance: any packet on the session restarts the timer).
    public private(set) var lastHeardFromServer = ContinuousClock.now
    /// Called once when the server closes our session (CloseSess to the WSS).
    private var peerCloseHandler: (@Sendable () -> Void)?

    public init(io: AppleTalkDatagramIO, sourceSocket: UInt8) {
        self.io = io
        self.sourceSocket = sourceSocket
    }

    public func setLocalNode(_ node: UInt8) {
        localNode = node
    }

    public func setServerNode(_ node: UInt8) {
        serverNode = node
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
    /// Multi-packet responses assembled at once (eight packets each).
    static let maxAssemblers = 16
    var assemblerCount: Int { responseAssemblers.count }

    /// Bind to the hardware address requests to the server are sent to.
    /// Responses cached before the binding are discarded.
    public func bindServerLink(_ target: AppleTalkLinkTarget) {
        serverLink = target
        earlyResponses.removeAll()
        responseAssemblers.removeAll()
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
    private var attentionHandler: (@Sendable (UInt16) -> Void)?
    /// Attentions recently reported, by transaction ID: a retransmission
    /// (same TID within `attentionWindow`) is answered again, reported once.
    private var recentAttentions: [(transactionID: UInt16, at: ContinuousClock.Instant)] = []
    static let attentionWindow: Duration = .seconds(10)
    static let maxRecentAttentions = 16

    public func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) {
        attentionHandler = handler
    }

    /// An Attention for our session arrived from its server session socket
    /// (already answered). Returns true when it is new and was reported.
    @discardableResult
    public func attentionArrived(transactionID: UInt16, code: UInt16) -> Bool {
        let now = ContinuousClock.now
        recentAttentions.removeAll { now - $0.at > Self.attentionWindow }
        if recentAttentions.contains(where: { $0.transactionID == transactionID }) { return false }
        if recentAttentions.count >= Self.maxRecentAttentions { recentAttentions.removeFirst() }
        recentAttentions.append((transactionID, now))
        attentionHandler?(code)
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

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        readTask = Task { await runLoop() }
        logger.info("PacketDispatcher started")
    }

    public func stop() {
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
            continuation.resume(returning: nil)
        }
        responseWaiters.removeAll()
        // Clear response assemblers
        responseAssemblers.removeAll()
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

    /// Wait for ATP response matching transaction ID
    public func waitForResponse(transactionID: UInt16, timeoutSeconds: Double) async -> ATPResponse? {
        if let response = earlyResponses.removeValue(forKey: transactionID) {
            return response
        }
        return await withCheckedContinuation { continuation in
            responseWaiters[transactionID] = continuation

            // Set up timeout task (stored so we can cancel it when response arrives)
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self?.timeoutResponse(transactionID: transactionID)
            }
            timeoutTasks[transactionID] = timeoutTask
        }
    }

    private func timeoutResponse(transactionID: UInt16) {
        timeoutTasks.removeValue(forKey: transactionID)
        if let cont = responseWaiters.removeValue(forKey: transactionID) {
            cont.resume(returning: nil)
        }
    }

    private func cancelTimeout(for transactionID: UInt16) {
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

    /// Clean up WriteContinue stream when done
    public func endWriteCapture(sequence: UInt16) {
        writeContinueEnabled = false
        let key = WriteKeyGenerator.makeKey(sessionID: sessionID, sequence: sequence)
        if let continuation = writeContinueContinuations.removeValue(forKey: key) {
            continuation.finish()
        }
    }

    private func cleanupWriteContinuation(key: UInt32) {
        writeContinueContinuations.removeValue(forKey: key)
    }

    // MARK: - Private

    private func runLoop() async {
        while isRunning && !Task.isCancelled {
            do {
                // readDDP blocks up to 1ms in BPF, no additional sleep needed
                if let datagram = try await io.readDDP() {
                    await dispatch(datagram)
                }
                // No sleep - BPF timeout provides natural pacing (returns nil on timeout)
            } catch {
                // BPF errors are permanent - device closed, read failed, etc.
                // Exit the loop instead of sleeping and retrying forever
                if !Task.isCancelled {
                    logger.error("read error (stopping dispatcher): \(error)")
                }
                isRunning = false
                break
            }
        }
        // Clean shutdown: cancel all pending waiters
        for (_, continuation) in responseWaiters {
            continuation.resume(returning: nil)
        }
        responseWaiters.removeAll()
        responseAssemblers.removeAll()
        // Finish all WriteContinue streams
        for (_, continuation) in writeContinueContinuations {
            continuation.finish()
        }
        writeContinueContinuations.removeAll()
    }

    private func dispatch(_ datagram: AppleTalkDatagram) async {
        // Filter out self-echoed packets (common in broadcast UDP tunnel mode)
        if AppleTalkPacketFilter.isSelfEcho(datagram: datagram, localNode: localNode) {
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
            let tid = header.transactionID
            let seq = header.bitmapOrSeq
            let hasEOM = ATPPacketBuilder.isEndOfMessage(header.control)
            let payloadSize = header.payload.count

            // Use ATPResponseRouter for response classification
            let responseType = ATPResponseRouter.classifyResponse(
                control: header.control,
                sequenceNumber: seq,
                payloadSize: payloadSize,
                hasAssemblerInProgress: responseAssemblers[tid] != nil
            )

            // Skip non-response packets (requests, releases)
            guard responseType != .notResponse else {
                // Fall through to WriteContinue handling or unhandled packet logging
                return handleNonResponse(header: header, datagram: datagram)
            }

            logger.trace("  TResp: TID=0x\(tid.hex(4)) seq=\(seq) EOM=\(hasEOM) payloadSize=\(payloadSize)")

            if responseType == .singlePacket {
                // Single-packet response - deliver immediately
                if let continuation = responseWaiters.removeValue(forKey: tid) {
                    cancelTimeout(for: tid)
                    logger.trace("  -> Single-packet response, delivering")
                    let response = ATPResponse(userBytes: header.userBytes, payload: header.payload, linkSource: datagram.linkSource)
                    continuation.resume(returning: response)
                    return
                } else {
                    // Cache for early delivery
                    logger.trace("  -> TID not in waiters, caching response")
                    if EarlyResponseCache.needsCleanup(currentSize: earlyResponses.count) {
                        earlyResponses.removeAll()
                    }
                    earlyResponses[tid] = ATPResponse(userBytes: header.userBytes, payload: header.payload, linkSource: datagram.linkSource)
                    return
                }
            }

            // Multi-packet response - use ATPResponseAssembler (no code duplication)
            if responseAssemblers[tid] == nil {
                // Bounded: a server sending many transactions' packets at
                // once cannot grow this without limit.
                guard responseWaiters[tid] != nil || responseAssemblers.count < Self.maxAssemblers else { return }
                responseAssemblers[tid] = (userBytes: header.userBytes, assembler: ATPResponseAssembler())
            }

            // Add packet to assembler and check if response is complete
            if let assembledPayload = responseAssemblers[tid]?.assembler.addPacket(sequence: seq, data: header.payload, isEOM: hasEOM) {
                // Response complete - deliver
                let userBytes = responseAssemblers[tid]?.userBytes ?? header.userBytes
                responseAssemblers.removeValue(forKey: tid)

                logger.trace("  -> Multi-packet complete: \(assembledPayload.count) bytes total")

                if let continuation = responseWaiters.removeValue(forKey: tid) {
                    cancelTimeout(for: tid)
                    let response = ATPResponse(userBytes: userBytes, payload: assembledPayload, linkSource: datagram.linkSource)
                    continuation.resume(returning: response)
                    return
                } else {
                    // Cache assembled response
                    if EarlyResponseCache.needsCleanup(currentSize: earlyResponses.count) {
                        earlyResponses.removeAll()
                    }
                    earlyResponses[tid] = ATPResponse(userBytes: userBytes, payload: assembledPayload, linkSource: datagram.linkSource)
                    return
                }
            } else {
                logger.trace("  -> Multi-packet: stored seq \(seq), total packets=\(responseAssemblers[tid]?.assembler.packetCount ?? 0)")
            }
            return
        }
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
        guard datagram.protocolType == ATPConstants.protocolType else {
            return nil
        }
        return ATPHeader(data: datagram.payload)
    }
}
