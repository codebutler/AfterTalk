// ASPServerSession.swift
// AFPServer
//
// An AFP session over AppleTalk (ASP).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import AppleTalkCore
import Logging
import Utilities

/// Server end of one ASP session (*Inside AppleTalk, 2nd Ed.*, Ch. 11).
actor ASPServerSessionImpl: AFPServerSession {
    private let logger = Logger(label: "com.codebutler.aftertalk.aspsession")

    public nonisolated let sessionID: UInt8
    public nonisolated var clientDescription: String { "\(clientAddress.network).\(clientAddress.node):\(clientAddress.socket)" }
    /// The workstation session socket (WSS) the session was opened from.
    nonisolated var workstationSocket: AppleTalkAddress { clientAddress }

    /// Whether a datagram comes from the node that opened this session.
    /// Session IDs are one byte, so a request naming one is honoured only
    /// from there. The node, not the socket: ASP fixes that workstation
    /// requests go to the SSS, not which socket they leave from (only the
    /// WSS, where server requests go, is named at OpenSess).
    /// Node and network 0 ("unknown": short DDP headers) match.
    nonisolated func isFromWorkstation(_ datagram: AppleTalkDatagram) -> Bool {
        (datagram.sourceNode == 0 || clientAddress.node == 0 || datagram.sourceNode == clientAddress.node)
            && (clientAddress.network == 0 || datagram.sourceNet == 0 || datagram.sourceNet == clientAddress.network)
    }

    nonisolated let clientAddress: AppleTalkAddress
    public nonisolated var workstationAddress: AppleTalkAddress? { clientAddress }
    /// Classic AppleTalk/ASP strictly supports AFP 1.1–2.2 (AFP 3.x is TCP/DSI-only per Apple AFP spec).
    public nonisolated var supportsAFP3: Bool { false }
    /// Underlying AppleTalk link class (`.localTalk` vs `.etherTalk`) for per-transport UAM policies.
    public nonisolated let transportKind: AFPTransportKind
    public nonisolated var maxReplyQuantum: Int { kATPMaxTransactionPayload }
    private weak var server: ASPServer?
    private var isClosed = false
    /// The server is stopping (`beginDrain`): no new command is handed to
    /// the AFP layer; each one is answered `drainReply` at once.
    private var draining = false
    private var drainReply: Int32 = 0
    /// Why the session ended, once it has.
    private(set) var endReason: AFPServerSessionEndReason?

    public func closeReason() async -> AFPServerSessionEndReason { endReason ?? .clientClosed }

    // Pending commands queue
    private var pendingCommands: [PendingCommand] = []
    /// Most commands held for the AFP layer. A workstation normally has one outstanding; ATP
    /// asks again for one that is dropped.
    private static let maxPendingCommands = 64
    private var commandContinuation: CheckedContinuation<PendingCommand?, Never>?

    // WriteContinue tracking: the response of each WriteContinue
    // transaction, by the requester's ATP rule (`ATPResponseAssembler`):
    // complete when every packet asked for arrived, or every packet up to
    // the one marked EOM. Also tracks STS (`0x08`) resend requests and the
    // responder's actual ATP source socket for `TRel` routing (Ch. 9 p. 9-23).
    /// How a wait for the data of a write ended.
    enum WriteContinueWaitResult {
        case complete
        case resendRequested
        case timedOut
    }

    /// The data of a write that has arrived so far.
    struct WriteContinueResponse {
        var assembler: ATPResponseAssembler
        var waiter: CheckedContinuation<WriteContinueWaitResult, Never>?
        var resendRequested = false
        var responderAddress: AppleTalkAddress?

        init(wanted: UInt8) { assembler = ATPResponseAssembler(requestBitmap: wanted) }

        /// Take one WriteContinueReply packet (ignored if not expected).
        mutating func receive(sequence: UInt8, data: Data, isEOM: Bool) -> ATPResponseProgress {
            assembler.receive(sequence: sequence, userBytes: 0, data: data, isEOM: isEOM)
        }

        var isComplete: Bool { assembler.isComplete }
        /// The packets asked for and not yet received.
        var missing: UInt8 { assembler.missingBitmap }
        var data: Data { assembler.payload }
    }
    private var writeContinues: [UInt16: WriteContinueResponse] = [:]
    /// How long one WriteContinue request waits before it is sent again, and
    /// how many times it is sent (plus bounded STS immediate resends per Ch. 9 p. 9-23).
    private static let writeContinueRetryNanoseconds: UInt64 = 2_000_000_000
    private static let writeContinueAttempts = 8
    private static let maxWriteContinueStatusResends = 8

    /// A command that waits for its turn.
    struct PendingCommand {
        let request: ATPRequest
        let sequence: UInt16
        let payload: Data
        let isWrite: Bool
    }

    /// The workstation's hardware address, bound at OpenSess (verified
    /// through AARP). Nil: intranode, or a link without hardware addresses.
    nonisolated let link: [UInt8]?
    /// The peer that the workstation's network belongs to.
    nonisolated let peerID: String?
    public nonisolated let isOriginVerified: Bool

    private var isLoggedIn = false
    private let openedAt = ContinuousClock.now

    public func noteLogin(_ loggedIn: Bool) { isLoggedIn = loggedIn }

    /// Whether the time for a login is over. The same limit as on a DSI session.
    func hasNotLoggedIn(by now: ContinuousClock.Instant) -> Bool {
        !isLoggedIn && now - openedAt > DSISessionClock.loginLimit
    }

    /// From the session's workstation node AND its bound hardware address.
    /// A hardware address change mid-session cannot be told from a hijack:
    /// such datagrams are dropped and the session ends by timeout.
    nonisolated func isOnSession(_ datagram: AppleTalkDatagram) -> Bool {
        isFromWorkstation(datagram) && datagram.linkSource == link
    }

    init(
        sessionID: UInt8,
        clientAddress: AppleTalkAddress,
        link: [UInt8]? = nil,
        transportKind: AFPTransportKind = .etherTalk,
        peerID: String? = nil,
        isOriginVerified: Bool = true,
        server: ASPServer
    ) {
        self.peerID = peerID
        self.isOriginVerified = isOriginVerified
        self.sessionID = sessionID
        self.clientAddress = clientAddress
        self.link = link
        self.transportKind = transportKind
        self.server = server
    }

    public func receiveCommand() async throws -> AFPIncomingCommand {
        while !isClosed && !draining {
            // Check for pending command
            if !pendingCommands.isEmpty {
                let cmd = pendingCommands.removeFirst()
                return try await received(cmd)
            }

            // Wait for next command
            let command = await withCheckedContinuation { (continuation: CheckedContinuation<PendingCommand?, Never>) in
                self.commandContinuation = continuation
            }

            guard let cmd = command else {
                throw ASPServerError.sessionClosed
            }
            // Queued just before the drain began: answered like any later one.
            if draining {
                await answerDraining(cmd)
                throw ASPServerError.sessionClosed
            }

            return try await received(cmd)
        }

        throw ASPServerError.sessionClosed
    }

    /// A command handed to the AFP layer, unless the server began stopping
    /// while its write data was still being collected: then it is answered
    /// like any command that arrives after the stop began.
    private func received(_ cmd: PendingCommand) async throws -> AFPIncomingCommand {
        receiving = true
        defer {
            receiving = false
            let waiters = receivedWaiters
            receivedWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        let command = await processCommand(cmd)
        guard !draining, !isClosed else {
            currentTransaction = nil
            if draining { await answerDraining(cmd) }
            await releaseWriteData()
            throw ASPServerError.sessionClosed
        }
        return command
    }

    /// A command is being received (its write data collected).
    private var receiving = false
    private var receivedWaiters: [CheckedContinuation<Void, Never>] = []

    private func processCommand(_ cmd: PendingCommand) async -> AFPIncomingCommand {
        // Extract AFP command code (first byte of payload, slice-safe via `.first`)
        let commandCode = cmd.payload.first ?? 0
        let afpPayload = cmd.payload

        var writeData: Data? = nil

        // If this is an FPWrite command (0x21), we need to handle WriteContinue
        if cmd.isWrite || commandCode == 0x21 || commandCode == 0xC0 {
            // FPWrite payload structure:
            // [0]: Command code (0x21)
            // [1]: Flag
            // [2-3]: ForkRefNum
            // [4-7]: Offset
            // [8-11]: ReqCount (number of bytes to write)

            if let reqCount = Self.writeDataLength(afpPayload) {
                if reqCount > 0 {
                    // Collect write data via ASP WriteContinue sent to the workstation's
                    // WSS (Inside AppleTalk, 2nd Ed., Ch. 11 p. 11-33: SPWrtContinue sends
                    // an ATP-XO TReq to the WSS registered at OpenSess, NOT to cmd.source,
                    // which may be a fresh per-request ephemeral socket on Apple IIgs /
                    // ProDOS16 AppleShare Workstation).
                    writeData = await collectWriteData(
                        source: workstationSocket,
                        sequence: cmd.sequence,
                        totalSize: reqCount
                    )
                }
            }
        }

        // Store transaction info for response
        currentTransaction = cmd

        return AFPIncomingCommand(
            commandCode: commandCode,
            payload: afpPayload,
            writeData: writeData
        )
    }

    /// The data an ASP Write carries, by AFP command: FPWrite's ReqCount
    /// (bytes 8-11), FPAddIcon's BitmapSize (bytes 18-19). Nil when the
    /// command block is too short to say.
    static func writeDataLength(_ payload: Data) -> Int? {
        let bytes = [UInt8](payload)
        switch bytes.first {
        case 0x21:
            guard bytes.count >= 12 else { return nil }
            let count = Int32(bitPattern: UInt32(bytes[8]) << 24 | UInt32(bytes[9]) << 16 | UInt32(bytes[10]) << 8 | UInt32(bytes[11]))
            return Int(max(0, count))
        case 0xC0:
            guard bytes.count >= 20 else { return nil }
            return Int(UInt16(bytes[18]) << 8 | UInt16(bytes[19]))
        default:
            return nil
        }
    }

    // Store current transaction for sendResponse
    private var currentTransaction: PendingCommand?

    public func sendResponse(_ response: AFPServerResponse) async throws {
        guard let server = server, let transaction = currentTransaction else {
            throw ASPServerError.noTransaction
        }

        try await server.sendResponse(
            to: transaction.request, errorCode: response.errorCode, payload: response.payload
        )
        await releaseWriteData()

        currentTransaction = nil
    }

    public func requestWriteData(bufferSize: Int) async throws -> Data {
        // This is called if we need more data beyond what WriteContinue already provided
        guard let transaction = currentTransaction else {
            throw ASPServerError.noTransaction
        }
        // Inside AppleTalk Ch. 11 p. 11-33: SPWrtContinue always targets the session's WSS.
        return await collectWriteData(source: workstationSocket, sequence: transaction.sequence, totalSize: bufferSize)
    }

    public func sendAttention(_ flags: UInt16) async throws {
        _ = await server?.sendAttention(sessionID: sessionID, code: flags)
    }

    /// Close the session from the server end: CloseSess to the workstation,
    /// then closed. Called once the session's last reply went out (a
    /// workstation cancels everything pending on the session when CloseSess
    /// arrives, Inside AppleTalk 11-36, so a reply sent after it is lost).
    public func close() async {
        if let server {
            await server.closeSession(self, reason: .serverStopped)
        } else {
            markClosed(.serverStopped)
        }
    }

    /// Stop handing commands to the AFP layer: the commands queued and every
    /// one that arrives from now on is answered `reply` (ServerGoingDown) at
    /// once; an idle `receiveCommand` throws. The command in progress, if
    /// any, still gets its own reply. The session stays registered (its
    /// exactly-once replies are still resent) until `close`.
    public func beginDrain(reply: Int32) async {
        guard !draining, !isClosed else { return }
        draining = true
        drainReply = reply
        commandContinuation?.resume(returning: nil)
        commandContinuation = nil
        let queued = pendingCommands
        pendingCommands.removeAll()
        for command in queued { await answerDraining(command) }
        // A write still collecting its data stops collecting; it is never
        // handed to the AFP layer, and its ServerGoingDown reply goes out
        // before this returns (so before the session's CloseSess).
        for tid in Array(writeContinues.keys) { wakeWriteContinue(tid) }
        if receiving { await withCheckedContinuation { receivedWaiters.append($0) } }
    }

    private func answerDraining(_ command: PendingCommand) async {
        try? await server?.sendResponse(to: command.request, errorCode: drainReply, payload: Data())
    }

    // MARK: - Internal Methods

    /// Hand a command to the AFP layer. `false` if it was dropped and will never be answered.
    func queueCommand(_ request: ATPRequest, sequence: UInt16, payload: Data, isWrite: Bool) -> Bool {
        guard !isClosed else { return false }
        let cmd = PendingCommand(request: request, sequence: sequence, payload: payload, isWrite: isWrite)
        if draining {
            Task { await self.answerDraining(cmd) }
            return true
        }

        if let continuation = commandContinuation {
            commandContinuation = nil
            continuation.resume(returning: cmd)
        } else if pendingCommands.count < Self.maxPendingCommands {
            pendingCommands.append(cmd)
        } else {
            logger.warning("Session \(sessionID): too many commands waiting; one dropped")
            return false
        }
        return true
    }

    /// Process an incoming `WriteContinueReply` ATP `TResp` packet, honoring `EOM` (`0x10`),
    /// `STS` (`0x08`, immediate resend request per *Inside AppleTalk, 2nd Ed.*, Ch. 9 p. 9-12 &
    /// p. 9-23 Step 6), and recording `responderAddress` so `TRel` targets `TResp.source`.
    func handleWriteContinueResponse(
        transactionID: UInt16,
        sequence: UInt8,
        endOfMessage: Bool,
        sendTransmissionStatus: Bool = false,
        responderAddress: AppleTalkAddress? = nil,
        payload: Data
    ) -> Bool {
        guard var response = writeContinues[transactionID] else { return false }
        if response.responderAddress == nil, let responderAddress {
            response.responderAddress = responderAddress
        }
        // Duplicates and packets not asked for are ignored (still honor STS on incomplete txn).
        let progress = response.receive(sequence: sequence, data: payload, isEOM: endOfMessage)
        if progress == .ignored && !sendTransmissionStatus {
            writeContinues[transactionID] = response
            return true
        }
        if response.isComplete {
            if let waiter = response.waiter {
                response.waiter = nil
                writeContinues[transactionID] = response
                waiter.resume(returning: .complete)
            } else {
                writeContinues[transactionID] = response
            }
            return true
        }
        // Inside AppleTalk Ch. 9 p. 9-23 Step 6: if STS is set on an incomplete transaction,
        // wake the requester immediately to retransmit TReq with the current missing bitmap.
        if sendTransmissionStatus {
            if let waiter = response.waiter {
                response.waiter = nil
                writeContinues[transactionID] = response
                waiter.resume(returning: .resendRequested)
            } else {
                response.resendRequested = true
                writeContinues[transactionID] = response
            }
            return true
        }
        writeContinues[transactionID] = response
        return true
    }

    /// Waits until the transaction's response is complete, the responder sets `STS`,
    /// or `nanoseconds` pass.
    private func waitForWriteContinue(_ tid: UInt16, nanoseconds: UInt64) async -> WriteContinueWaitResult {
        guard var existing = writeContinues[tid] else { return .complete }
        if existing.isComplete { return .complete }
        if existing.resendRequested {
            existing.resendRequested = false
            writeContinues[tid] = existing
            return .resendRequested
        }
        if draining || isClosed { return .timedOut }
        let timeout = Task { [weak self] in
            // Only wake the waiter if the sleep actually elapsed; swallowing CancellationError
            // would immediately fire `wakeWriteContinue(tid)` on cancellation and prematurely
            // time out the next STS-triggered wait on the same `tid`.
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.wakeWriteContinue(tid)
        }
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<WriteContinueWaitResult, Never>) in
            writeContinues[tid]?.waiter = continuation
        }
        timeout.cancel()
        if writeContinues[tid]?.isComplete ?? false { return .complete }
        return result
    }

    private func wakeWriteContinue(_ tid: UInt16) {
        if let waiter = writeContinues[tid]?.waiter {
            writeContinues[tid]?.waiter = nil
            waiter.resume(returning: .timedOut)
        }
    }

    func markClosed(_ reason: AFPServerSessionEndReason = .clientClosed) {
        if endReason == nil { endReason = reason }
        isClosed = true
        commandContinuation?.resume(returning: nil)
        commandContinuation = nil
        // Queued commands will never be answered.
        for pending in pendingCommands {
            let server = self.server
            Task { await server?.abandon(pending.request) }
        }
        pendingCommands.removeAll()
        // A write waiting for its data stops waiting.
        for tid in Array(writeContinues.keys) { wakeWriteContinue(tid) }
    }

    // MARK: - Write Data Collection

    /// Collects the data of one FPWrite: ONE WriteContinue transaction for
    /// up to an ATP transaction's worth of bytes (eight packets), its
    /// response gathered packet by packet and released with TRel. A write
    /// larger than that comes back as fewer bytes written; the client sends
    /// the rest in a further FPWrite, as ASP intends. (Asking for a second
    /// WriteContinue on the same Write is never answered by a classic Mac.)
    private func collectWriteData(source: AppleTalkAddress, sequence: UInt16, totalSize: Int) async -> Data {
        guard let server = server, totalSize > 0 else { return Data() }
        let size = min(totalSize, kATPMaxTransactionPayload)
        let wanted = ASPServer.packetBitmap(forBytes: size)
        let tid = UInt16.random(in: 1...65535)
        writeContinues[tid] = WriteContinueResponse(wanted: wanted)
        defer { writeContinues[tid] = nil }

        var complete = false
        var statusResends = 0
        for attempt in 0..<Self.writeContinueAttempts where !isClosed && !draining {
            var sendAgain = true
            while sendAgain && !isClosed && !draining {
                sendAgain = false
                let missing = writeContinues[tid]?.missing ?? 0
                let bitmapToSend = (attempt == 0 && statusResends == 0) || missing == 0 ? wanted : missing
                do {
                    _ = try await server.sendWriteContinue(
                        to: source,
                        link: link,
                        sessionID: sessionID,
                        sequence: sequence,
                        bufferSize: size,
                        transactionID: tid,
                        bitmap: bitmapToSend
                    )
                } catch {
                    logger.error("WriteContinue failed: \(error)")
                    return Data()
                }
                switch await waitForWriteContinue(tid, nanoseconds: Self.writeContinueRetryNanoseconds) {
                case .complete:
                    complete = true
                case .resendRequested where statusResends < Self.maxWriteContinueStatusResends:
                    // Inside AppleTalk Ch. 9 p. 9-23 Step 6: responder set STS; immediately
                    // retransmit TReq with the remaining missing bitmap and reset the retry timer.
                    statusResends += 1
                    sendAgain = true
                case .resendRequested, .timedOut:
                    break
                }
                if complete { break }
            }
            if complete { break }
        }
        guard complete, let response = writeContinues[tid] else {
            logger.error("WriteContinue tid=\(tid): no complete response")
            return Data()
        }
        // Inside AppleTalk Ch. 9 p. 9-23 Step 7: TRel goes to the responder's ATP socket
        // (`TResp.source`), falling back to `source` (WSS) only if unavailable.
        await releaseWriteData()
        unreleased = (response.responderAddress ?? source, tid)
        return response.data.prefix(totalSize)
    }

    /// The transaction that brought the data of the Write in progress, until its TRel is sent.
    private var unreleased: (responder: AppleTalkAddress, transactionID: UInt16)?

    /// Releases the data of a Write (ATP TRel). This must come after the Write's reply: System 7.5.5
    /// freezes for good when the reply arrives while its ASP driver is still handling the release
    /// (docs/reverse-engineering/09-appletalk-core-aurp.md, section 5.3).
    private func releaseWriteData() async {
        guard let (responder, transactionID) = unreleased else { return }
        unreleased = nil
        try? await server?.sendRelease(to: responder, link: link, transactionID: transactionID)
    }
}
