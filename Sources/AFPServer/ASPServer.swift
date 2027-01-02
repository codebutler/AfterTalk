// ASPServer.swift
// AFPServer
//
// ASP (AppleTalk Session Protocol) server transport for EtherTalk connections.
// Inverts the ASPClient logic to accept incoming connections.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import AFPProtocol
public import AppleTalkCore
import Logging
import Utilities

// MARK: - Error Types

/// Reasons an ASP exchange with a workstation ends early.
enum ASPServerError: Error {
    case sessionClosed
    case noTransaction
    case timeout
}

// MARK: - ASP Constants

/// Function codes and limits of the AppleTalk Session Protocol (*Inside AppleTalk, 2nd Ed.*, Ch. 11).
enum ASPConstants {
    static let functionClose: UInt8 = 1
    static let functionCommand: UInt8 = 2
    static let functionGetStatus: UInt8 = 3
    static let functionOpen: UInt8 = 4
    static let functionTickle: UInt8 = 5
    static let functionWrite: UInt8 = 6
    static let functionWriteContinue: UInt8 = 7
    static let functionAttention: UInt8 = 8
    static let version: UInt16 = 0x0100
    /// `aspBadVersNum`: the OpenSess names an ASP version the server does not speak (Ch. 11 p. 11-27).
    static let errorBadVersNum: Int16 = -1066
}

// MARK: - Helper Functions

/// Maximum ATP payload size per packet (after 8-byte ATP header)
/// Classic Mac OS ATP buffers are sized for LocalTalk's 578-byte limit,
/// even when running over EtherTalk. Larger packets get truncated.
public let kATPMaxPayloadSize = 578

/// Maximum packets per ATP transaction (bitmap is 8 bits, one per packet)
public let kATPMaxPacketsPerTransaction = 8

/// Maximum total payload per ATP transaction (8 packets x 578 bytes)
public let kATPMaxTransactionPayload = kATPMaxPacketsPerTransaction * kATPMaxPayloadSize  // 4624

// MARK: - OpenSession Cache Types (for ATP retransmission deduplication)

/// ASP session maintenance at the server end (Inside AppleTalk 11-34): the
/// server tickles each session's workstation socket every `tickleInterval`
/// and closes a session it has heard nothing on for `maintenanceTimeout`.
public struct ASPServerTiming: Sendable, Equatable {
    public var tickleInterval: Duration
    public var maintenanceTimeout: Duration

    public init(tickleInterval: Duration = .seconds(30), maintenanceTimeout: Duration = .seconds(120)) {
        self.tickleInterval = tickleInterval
        self.maintenanceTimeout = maintenanceTimeout
    }

    public static let standard = ASPServerTiming()
}

/// Why a server session ended.
public enum AFPServerSessionEndReason: UInt8, Sendable, Equatable {
    /// The workstation sent CloseSess (normally after FPLogout).
    case clientClosed = 1
    /// Nothing heard from the workstation for the session maintenance timeout.
    case timedOut = 2
    /// The server stopped (a CloseSess was sent to the workstation).
    case serverStopped = 3
}

/// One answered exactly-once transaction, kept until its TRel (or its
/// release timer) so a retransmitted request is answered with the same
/// response instead of being executed again (Inside AppleTalk ch. 9).
/// ASP server for AppleTalk (EtherTalk) connections
public actor ASPServer: AFPServerTransport {
    private let logger = Logger(label: "com.codebutler.aftertalk.aspserver")

    public let serverName: String
    private let link: AppleTalkServerLink
    /// The server listening socket (SLS), which everything the server sends leaves from. 250, unless
    /// the server was given a bound socket or the transport has only one.
    private let socket: any AppleTalkServerSocket
    public let timing: ASPServerTiming

    // Session management
    private var sessions: [UInt8: ASPServerSessionImpl] = [:]
    private var lastHeard: [UInt8: ContinuousClock.Instant] = [:]
    private var nextSessionID: UInt8 = 2  // Start at 2 - Mac OS seems to expect this
    private var acceptingSessions = true

    /// For each session, the Commands and Writes being carried out and the replies kept for their
    /// repeats. A classic Mac's ATP release timer is 30 s; replies are kept a little longer. A
    /// workstation can have several sessions, and the end of one must not make the server carry out a
    /// command of another a second time.
    private var responders: [UInt8: ATPResponder] = [:]
    /// The same for OpenSess. Separate, because an OpenSess can come from anyone: it must never be
    /// answered with the reply to a session's command, or block one that has the same transaction ID.
    private var openResponder = ATPResponder(extraHold: .seconds(10))
    /// The OpenSess that opened each session.
    private var openRequests: [UInt8: ATPRequest.ID] = [:]

    /// Attention requests awaiting their AttentionReply, by transaction ID.
    private var attentionWaiters: [UInt16: (sessionID: UInt8, waiter: CheckedContinuation<Bool, Never>)] = [:]
    /// Session datagrams dropped because they came from a hardware address
    /// other than the one the session is bound to.
    public private(set) var foreignLinkDrops = 0
    /// OpenSess requests refused because the requester's protocol address
    /// answers AARP from another hardware address.
    public private(set) var refusedOpenSessions = 0
    /// OpenSess requests dropped by the verification rate limits.
    public private(set) var verificationsDropped = 0
    private struct VerificationJob {
        let datagram: AppleTalkDatagram
        let request: ATPRequest
        let requester: AppleTalkAddress
    }
    /// OpenSess requests waiting for verification: at most one per hardware
    /// address, in arrival order, bounded (the oldest is evicted).
    private var verificationQueue: [[UInt8]: VerificationJob] = [:]
    private var verificationOrder: [[UInt8]] = []
    private var runningVerifications: Set<[UInt8]> = []
    static let maxConcurrentVerifications = 4
    static let maxQueuedVerifications = 32

    // Server info for GetStatus
    private var serverInfoPayload: Data = Data()
    /// Optional per-requester `FPGetSrvrInfo` provider (e.g. so verified P2P peers
    /// receive `"No User Authent"` even when local LAN `allowGuest == false`).
    private var serverInfoProvider: (@Sendable (AppleTalkAddress) -> Data)?

    /// Which peer an address belongs to, and whether that peer's link delivered an `OpenSess`
    /// (``AFPServerConfig/sessionOriginResolver``, ``AFPServerConfig/peerLinkVerifier``).
    private var peerOrigin: (@Sendable (AppleTalkAddress?) -> AFPSessionOrigin)?
    private var arrivedOverPeerLink: (@Sendable (AFPSessionOpening) -> Bool)?

    // Session stream and continuation (created together to avoid race)
    private let sessionStream: AsyncStream<any AFPServerSession>
    private let sessionContinuation: AsyncStream<any AFPServerSession>.Continuation

    private var isRunning = false
    private var readTask: Task<Void, Never>?
    private var maintenanceTask: Task<Void, Never>?

    public init(
        name: String,
        interface: String,
        localNode: UInt8,
        network: UInt16 = 0xFF00,
        timing: ASPServerTiming = .standard,
        ioFactory: (() throws -> any AppleTalkDatagramIO)? = nil
    ) async throws {
        self.serverName = name
        self.timing = timing

        // Create session stream and continuation together - no race condition
        let (stream, continuation) = AsyncStream.makeStream(of: (any AFPServerSession).self)
        self.sessionStream = stream
        self.sessionContinuation = continuation

        let io: any AppleTalkDatagramIO
        if let factory = ioFactory {
            io = try factory()
        } else {
            #if os(WASI)
            throw AppleTalkIOError.rawDevicesUnavailable
            #else
            // Use new NIO-based I/O for better performance
            io = AppleTalkIOAdapter()
            #endif
        }

        // A transport that finds its own address keeps it. Otherwise node 0 stands for "find a free
        // one" (Inside AppleTalk, 2nd Ed., Ch. 2 pp. 2-12–2-16 & Ch. 8 p. 8-14): a fixed one such as
        // 65280.1 would collide with real Macs in the startup range.
        let fixed = localNode == 0 || io is any AppleTalkSelfAddressingIO
            ? nil : AppleTalkAddress(network: network, node: localNode, socket: 0)
        self.link = AppleTalkServerLink(io: io, interface: interface, address: fixed)
        self.socket = try await link.open(socket: Self.defaultSocket)
        logger.info("ASPServer initialized on \(socket.boundAddress)")
    }

    static let defaultSocket: UInt8 = 250

    public nonisolated var incomingSessions: AsyncStream<any AFPServerSession> {
        sessionStream
    }

    /// Transport classification of this ASP listener (`.localTalk` for TashTalk / LToUDP,
    /// `.etherTalk` for EtherTalk / AURP), used for per-transport UAM policies (`Netatalk #3280`).
    public nonisolated var transportKind: AFPTransportKind {
        socket.isNonExtendedLocalTalk ? .localTalk : .etherTalk
    }

    /// Set the server info payload (built by AFPServer)
    public func setServerInfo(_ payload: Data) {
        self.serverInfoPayload = payload
    }

    /// Set an optional per-requester `FPGetSrvrInfo` provider evaluated on each `ASPGetStatus`
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 11 p. 11-26, Ch. 13 pp. 13-95–13-97).
    ///
    /// Used by ``AFPServerCore`` to advertise `"No User Authent"` to verified P2P peer
    /// networks even when local LAN `allowGuest == false`, while continuing to serve the
    /// restricted local LAN status block to non-P2P requesters.
    public func setServerInfoProvider(_ provider: (@Sendable (AppleTalkAddress) -> Data)?) {
        self.serverInfoProvider = provider
    }

    /// Tells the sessions of peers from those of local clients.
    func setPeerChecks(
        origin: @escaping @Sendable (AppleTalkAddress?) -> AFPSessionOrigin,
        arrivedOverLink: (@Sendable (AFPSessionOpening) -> Bool)?
    ) {
        peerOrigin = origin
        arrivedOverPeerLink = arrivedOverLink
    }

    /// Register a name for NBP advertisement
    public func registerNBP(object: String, type: String = "AFPServer", zone: String = "*") {
        do {
            try socket.registerNBPName(
                object: NBPNameMatcher.fitted(object), type: NBPNameMatcher.fitted(type), zone: NBPNameMatcher.fitted(zone)
            )
        } catch {
            logger.error("NBP registration of \(object):\(type)@\(zone) failed: \(error)")
            return
        }
        logger.info("Registered NBP name: \(object):\(type)@\(zone)")
    }

    public func startListening() async throws {
        guard !isRunning else { return }
        isRunning = true

        // Start our packet handler loop
        readTask = Task { await self.runServerLoop() }
        maintenanceTask = Task { await self.runMaintenance() }

        logger.info("ASPServer started listening on \(socket.boundAddress)")
    }

    /// Close every session (CloseSess to each workstation, best effort, one
    /// try: a lost CloseSess leaves the workstation to its session timer)
    /// and accept no new ones. The listening socket stays open, so the
    /// sessions' last responses still go out; `stopListening` closes it.
    public func closeAllSessions(reason: AFPServerSessionEndReason = .serverStopped) async {
        acceptingSessions = false
        let open = sessions.sorted { $0.key < $1.key }
        for (sessionID, _) in open { await forget(sessionID) }
        for (sessionID, session) in open {
            await sendCloseSession(sessionID: sessionID, to: session)
            await session.markClosed(reason)
        }
    }

    /// Accept no new sessions (OpenSess is refused); open ones carry on.
    public func stopAcceptingSessions() {
        acceptingSessions = false
    }

    /// Close one session from the server end: CloseSess to its workstation
    /// (best effort, one try, as `closeAllSessions`), then the session is
    /// closed. Only the session still registered under its ID: an ID may
    /// already belong to a newer session.
    func closeSession(_ session: ASPServerSessionImpl, reason: AFPServerSessionEndReason) async {
        if sessions[session.sessionID] === session {
            await forget(session.sessionID)
            await sendCloseSession(sessionID: session.sessionID, to: session)
        }
        await session.markClosed(reason)
    }

    public func stopListening() async {
        acceptingSessions = false
        if !sessions.isEmpty { await closeAllSessions() }
        isRunning = false
        readTask?.cancel()
        readTask = nil
        maintenanceTask?.cancel()
        maintenanceTask = nil
        for (_, entry) in attentionWaiters { entry.waiter.resume(returning: false) }
        attentionWaiters.removeAll()

        await link.close(socket)

        sessionContinuation.finish()
        logger.info("ASPServer stopped")
    }

    public func handleGetStatus() async throws -> Data {
        return serverInfoPayload
    }

    // MARK: - Server Loop

    private func runServerLoop() async {
        while isRunning, !Task.isCancelled, let datagram = try? await socket.readDDP() {
            await handleDatagram(datagram)
        }
        // The socket was closed under the server: nothing will arrive any more.
        guard isRunning, !Task.isCancelled else { return }
        isRunning = false
        sessionContinuation.finish()
    }

    /// Session maintenance: tickle every workstation, expire silent sessions.
    private func runMaintenance() async {
        let timing = self.timing
        while !Task.isCancelled {
            try? await Task.sleep(for: timing.tickleInterval)
            if Task.isCancelled { return }
            await maintainSessions()
        }
    }

    func maintainSessions(now: ContinuousClock.Instant = .now) async {
        for sessionID in responders.keys { responders[sessionID]?.removeExpired(now: now) }
        openResponder.removeExpired(now: now)
        for (sessionID, session) in sessions.sorted(by: { $0.key < $1.key }) {
            let heard = lastHeard[sessionID] ?? now
            if now - heard > timing.maintenanceTimeout {
                logger.info("Session \(sessionID): nothing heard for \(now - heard), closing")
                await forget(sessionID)
                await session.markClosed(.timedOut)
                continue
            }
            if await session.hasNotLoggedIn(by: now) {
                logger.info("Session \(sessionID) never logged in, closing")
                await closeSession(session, reason: .timedOut)
                continue
            }
            await sendTickle(sessionID: sessionID, to: session)
        }
    }

    /// Any datagram on a session restarts its maintenance timer, and
    /// (at most every 30 s) renews the trust in the session's bound
    /// hardware address.
    private func heard(_ sessionID: UInt8) {
        guard let session = sessions[sessionID] else { return }
        let now = ContinuousClock.now
        lastHeard[sessionID] = now
        if let link = session.link, let socket = socket as? AppleTalkSocket,
           lastTrustRenewal[sessionID].map({ now - $0 > .seconds(30) }) ?? true {
            lastTrustRenewal[sessionID] = now
            let owner = session.workstationSocket
            Task { await socket.ownerHeard(owner, mac: link) }
        }
    }
    private var lastTrustRenewal: [UInt8: ContinuousClock.Instant] = [:]
    /// A Mac opens one session per server; more are left behind by restarts.
    private static let maxSessionsPerNode = 32
    /// The same limit for one peer, which can use every node number of its network.
    private static let maxSessionsPerPeer = 32
    /// Session IDs being opened (held across an await in OpenSess).
    private var reservedSessionIDs: Set<UInt8> = []

    /// Drop a session's state and unpin its binding.
    @discardableResult
    private func forget(_ sessionID: UInt8) async -> ASPServerSessionImpl? {
        lastHeard.removeValue(forKey: sessionID)
        lastTrustRenewal.removeValue(forKey: sessionID)
        guard let session = sessions.removeValue(forKey: sessionID) else { return nil }
        // A request cut off by the close never completes; left here, a later one with the same
        // transaction ID would be taken for its retransmission and dropped.
        responders[sessionID] = nil
        if let request = openRequests.removeValue(forKey: sessionID) { openResponder.forget(request) }
        if session.link != nil, let verifier = socket as? any AppleTalkLinkVerifying {
            let workstation = session.workstationSocket
            await verifier.unpinBinding(AppleTalkAddress(network: workstation.network, node: workstation.node, socket: 0))
        }
        return session
    }

    private func heardFrom(_ datagram: AppleTalkDatagram) {
        for (id, session) in sessions where session.isOnSession(datagram) {
            heard(id)
        }
    }

    /// A datagram naming a session's workstation but arriving from another
    /// hardware address: dropped, counted, never answered.
    private func isForeign(_ datagram: AppleTalkDatagram) -> Bool {
        let claimed = sessions.values.filter { $0.isFromWorkstation(datagram) }
        guard !claimed.isEmpty, !claimed.contains(where: { $0.isOnSession(datagram) }) else { return false }
        foreignLinkDrops += 1
        logger.warning("Dropped a session datagram from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket) arriving from another hardware address")
        return true
    }

    private func handleDatagram(_ datagram: AppleTalkDatagram) async {
        // Log packets at trace level
        logger.trace("Datagram: type=\(datagram.protocolType) to socket=\(datagram.destinationSocket) from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        guard datagram.protocolType == DDPConstants.protocolATP else { return }

        guard let header = ATPHeader(data: datagram.payload) else {
            logger.warning("Failed to parse ATP header from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")
            return
        }

        let controlType = header.control & ATPPacketBuilder.controlMask

        // Check if it's a request
        guard controlType == ATPPacketBuilder.requestControl else {
            if isForeign(datagram) { return }
            if controlType == ATPPacketBuilder.responseControl {
                heardFrom(datagram)
                if let entry = attentionWaiters[header.transactionID],
                   let session = sessions[entry.sessionID], session.isOnSession(datagram) {
                    attentionWaiters.removeValue(forKey: header.transactionID)
                    entry.waiter.resume(returning: true)
                    return
                }
                await handleWriteContinueResponse(header: header, from: datagram)
            } else if controlType == ATPPacketBuilder.releaseControl {
                heardFrom(datagram)
                // TRel: the requester has the response; drop what was kept for it.
                for sessionID in responders.keys { _ = responders[sessionID]?.receive(datagram) }
                _ = openResponder.receive(datagram)
                logger.trace("ATP TRel for tid=\(header.transactionID)")
            } else {
                logger.debug("Unknown ATP control: 0x\(header.control.hex(2)) tid=\(header.transactionID)")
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

    // MARK: - Replies

    /// Send the response to `request` back to its sender, directly to the
    /// hardware address the request came from (the response to THAT request
    /// only; nothing is cached or learned).
    private func reply(to request: AppleTalkDatagram, packets: [Data]) async throws {
        let destination = AppleTalkAddress(network: request.sourceNet, node: request.sourceNode, socket: request.sourceSocket)
        try await reply(to: destination, linkSource: request.linkSource, packets: packets)
    }

    private func reply(to destination: AppleTalkAddress, linkSource: [UInt8]?, packets: [Data]) async throws {
        try await socket.sendDDPReplies(
            destination: destination, protocolType: DDPConstants.protocolATP, payloads: packets, replyingTo: linkSource
        )
    }

    /// Send to a session's workstation: always to the hardware address the
    /// session was bound to at OpenSess (nil: intranode or a link without
    /// hardware addresses, through the I/O as usual).
    private func send(to session: ASPServerSessionImpl, destination: AppleTalkAddress? = nil, packets: [Data]) async throws {
        try await reply(to: destination ?? session.workstationSocket, linkSource: session.link, packets: packets)
    }

    // MARK: - Request Handlers

    /// Handle an `ASPGetStatus` (function 3) request by returning the `FPGetSrvrInfo` payload.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.* Ch. 11 p. 11-26 and Ch. 13 p. 13-96, `ASPGetStatus` may
    /// span up to 8 ATP response packets (`kATPMaxPayloadSize = 578` bytes each) when the
    /// status block includes a 256-byte `ICN#` volume icon, multiple UAMs, and AFP 2.2 metadata.
    private func handleGetStatusRequest(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        logger.debug("GetStatus request from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        let requester = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )
        let payload = serverInfoProvider?(requester) ?? serverInfoPayload

        // Split across ATP response packets (<= 578B each) and honor the caller's ATP bitmap
        // so partial retransmissions only resend requested sequence numbers.
        let allPackets = Self.responsePackets(
            transactionID: header.transactionID,
            errorCode: 0,
            payload: payload
        )
        let wanted = header.bitmapOrSeq
        let packets = wanted == 0
            ? allPackets
            : allPackets.enumerated().filter { wanted & (1 << UInt8(min($0.offset, 7))) != 0 }.map(\.element)

        do {
            try await reply(to: datagram, packets: packets.isEmpty ? allPackets : packets)
        } catch {
            logger.error("Failed to send GetStatus response: \(error)")
        }
    }

    private func handleOpenSession(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let wssSocket = UInt8((header.userBytes >> 16) & 0xFF)
        let version = UInt16(header.userBytes & 0xFFFF)

        logger.debug("OpenSession request: userBytes=0x\(header.userBytes.hex(8)) WSS=\(wssSocket) version=0x\(version.hex(4)) tid=\(header.transactionID) from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        // The OpenSess user bytes carry the ASP version, and a server refuses any it does not speak
        // with aspBadVersNum (Inside AppleTalk, 2nd Ed., Ch. 11 p. 11-27 and Fig. 11-9). Only 0x0100
        // exists. This also keeps an OpenSess shaped like a PAP OpenConn (`04 01 00 00`, version 0)
        // from opening a session past a peer's printing-only permission (`PeerServiceGate`).
        guard version == ASPConstants.version else {
            logger.debug("OpenSession refused: ASP version 0x\(version.hex(4)) is not 0x\(ASPConstants.version.hex(4))")
            await sendOpenSessionError(
                transactionID: header.transactionID, to: datagram, errorCode: ASPConstants.errorBadVersNum
            )
            return
        }

        // OpenSess is an exactly-once request (Inside AppleTalk, 2nd Ed., Ch. 11 p. 11-27). One sent
        // without the XO bit is handled as such too: a repeat must not open a second session.
        let incoming = ATPRequest(
            packet: ATPHeader(
                control: header.control | ATPPacketBuilder.exactlyOnceBit, bitmapOrSeq: header.bitmapOrSeq,
                transactionID: header.transactionID, userBytes: header.userBytes, payload: header.payload
            ),
            requester: datagramSource(datagram),
            linkSource: datagram.linkSource
        )
        let request: ATPRequest
        switch openResponder.receive(incoming) {
        case .request(let new):
            request = new
        case .repeated(_, let packets):
            logger.debug("OpenSession retransmission detected (tid=\(header.transactionID)), resending the response")
            try? await reply(to: datagram, packets: packets)
            return
        case nil:
            // Its sender is still being verified.
            return
        }

        guard acceptingSessions else {
            // aspServerBusy: the server is going away.
            openResponder.abandon(request)
            await sendOpenSessionError(transactionID: header.transactionID, to: datagram, errorCode: -1071)
            return
        }

        // Who is asking? The requester's protocol address must answer AARP
        // from the hardware address this OpenSess came from; the session is
        // then bound to that hardware address. Verified off the read loop.
        if let link = datagram.linkSource, let verifier = socket as? any AppleTalkLinkVerifying {
            // A second OpenSess from a hardware address that already has one
            // pending gets no new slot. The Mac asks again.
            guard !runningVerifications.contains(link), verificationQueue[link] == nil else {
                verificationsDropped += 1
                openResponder.abandon(request)
                return
            }
            let requester = AppleTalkAddress(network: datagram.sourceNet, node: datagram.sourceNode, socket: 0)
            // Already trusted as an answer for this MAC: no request needed.
            if await verifier.isTrustedBinding(requester, expected: link) {
                await openVerifiedSession(request, from: datagram, verified: true)
                return
            }
            guard !runningVerifications.contains(link), verificationQueue[link] == nil else {
                openResponder.abandon(request)
                return
            }
            if verificationQueue.count >= Self.maxQueuedVerifications, let oldest = verificationOrder.first {
                verificationOrder.removeFirst()
                if let evicted = verificationQueue.removeValue(forKey: oldest) {
                    openResponder.abandon(evicted.request)
                }
                verificationsDropped += 1
            }
            verificationQueue[link] = VerificationJob(datagram: datagram, request: request, requester: requester)
            verificationOrder.append(link)
            startVerifications(verifier)
            return
        }
        await openVerifiedSession(request, from: datagram, verified: true)
    }

    /// Run queued verifications, a few at a time, one hardware address after
    /// another (each has at most one pending, so FIFO is round-robin).
    private func startVerifications(_ verifier: any AppleTalkLinkVerifying) {
        while runningVerifications.count < Self.maxConcurrentVerifications, !verificationOrder.isEmpty {
            let link = verificationOrder.removeFirst()
            guard let job = verificationQueue.removeValue(forKey: link) else { continue }
            runningVerifications.insert(link)
            Task {
                let verified = await verifier.verifyBinding(job.requester, expected: link)
                await self.verificationFinished(job, link: link, verified: verified, verifier: verifier)
            }
        }
    }

    private func verificationFinished(_ job: VerificationJob, link: [UInt8], verified: Bool, verifier: any AppleTalkLinkVerifying) async {
        runningVerifications.remove(link)
        await openVerifiedSession(job.request, from: job.datagram, verified: verified)
        startVerifications(verifier)
    }

    private func openVerifiedSession(_ request: ATPRequest, from datagram: AppleTalkDatagram, verified: Bool) async {
        let header = request.packet
        // Only an opened session is kept for repeats. A Mac that was refused may ask again with the
        // same transaction ID. (Without effect once the reply is kept.)
        defer { openResponder.abandon(request) }
        let wssSocket = UInt8((header.userBytes >> 16) & 0xFF)
        guard verified else {
            refusedOpenSessions += 1
            logger.warning("OpenSess from \(datagram.sourceNet).\(datagram.sourceNode) refused: its address is not verified as that hardware address's")
            // aspServerBusy: the server cannot accept the session.
            await sendOpenSessionError(transactionID: header.transactionID, to: datagram, errorCode: -1071)
            return
        }
        guard acceptingSessions, isRunning else { return }

        // One node may not take every session ID there is.
        let held = sessions.values.count {
            $0.workstationSocket.node == datagram.sourceNode && $0.workstationSocket.network == datagram.sourceNet
        }
        // Nor may one peer.
        let source = datagramSource(datagram)
        let peerID = peerOrigin?(source).peerID
        let isOriginVerified = peerID == nil || arrivedOverPeerLink?(AFPSessionOpening(
            source: source, transactionID: header.transactionID, userBytes: header.userBytes
        )) ?? true
        let heldByPeer = peerID.map { peer in
            sessions.values.count { $0.peerID == peer && $0.isOriginVerified == isOriginVerified }
        } ?? 0
        // Allocate session ID
        let sessionID = held < Self.maxSessionsPerNode && heldByPeer < Self.maxSessionsPerPeer ? allocateSessionID() : 0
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

        // The ID is reserved across the await below: nothing else takes
        // it, and the state checked above is checked again after it.
        reservedSessionIDs.insert(sessionID)
        // The session's binding is pinned while it lives (never evicted).
        let workstation = AppleTalkAddress(network: datagram.sourceNet, node: datagram.sourceNode, socket: 0)
        let verifier = datagram.linkSource == nil ? nil : socket as? any AppleTalkLinkVerifying
        if let link = datagram.linkSource, let verifier {
            guard await verifier.pinBinding(workstation, mac: link) else {
                reservedSessionIDs.remove(sessionID)
                refusedOpenSessions += 1
                await sendOpenSessionError(transactionID: header.transactionID, to: datagram, errorCode: -1071)
                return
            }
        }
        reservedSessionIDs.remove(sessionID)
        guard acceptingSessions, isRunning, sessions[sessionID] == nil else {
            // The server began stopping meanwhile.
            await verifier?.unpinBinding(workstation)
            await sendOpenSessionError(transactionID: header.transactionID, to: datagram, errorCode: -1071)
            return
        }

        // Create session
        let session = ASPServerSessionImpl(
            sessionID: sessionID,
            clientAddress: clientAddress,
            link: datagram.linkSource,
            transportKind: transportKind,
            peerID: peerID,
            isOriginVerified: isOriginVerified,
            server: self
        )
        sessions[sessionID] = session
        responders[sessionID] = ATPResponder(extraHold: .seconds(10))
        openRequests[sessionID] = request.id
        lastHeard[sessionID] = .now

        // Send OpenSession response: SSS (byte 0), SessionID (byte 1), Error (bytes 2-3)
        let slsSocket = socket.boundAddress.socket
        let responseUserBytes: UInt32 = UInt32(slsSocket) << 24 | UInt32(sessionID) << 16 | 0

        logger.debug("OpenSession response: SSS=\(slsSocket) sessionID=\(sessionID) tid=\(header.transactionID) -> \(clientAddress.network).\(clientAddress.node)")

        let packets = openResponder.reply(to: request, userBytes: responseUserBytes, payload: Data())

        do {
            try await reply(to: datagram, packets: packets)
            // Closed meanwhile (the server stopping): nothing to hand on.
            guard sessions[sessionID] === session else { return }
            logger.info("Session \(sessionID) opened for client \(clientAddress.node):\(clientAddress.socket)")

            // Yield the session
            sessionContinuation.yield(session)
        } catch {
            logger.error("Failed to send OpenSession response: \(error)")
            // Also drops the kept reply.
            await forget(sessionID)
        }
    }

    private func sendOpenSessionError(transactionID: UInt16, to datagram: AppleTalkDatagram, errorCode: Int16) async {
        let responseUserBytes: UInt32 = UInt32(UInt16(bitPattern: errorCode))
        let response = ATPPacketBuilder.responsePacket(
            transactionID: transactionID,
            sequenceNumber: 0,
            userBytes: responseUserBytes,
            payload: Data(),
            endOfMessage: true
        )
        try? await reply(to: datagram, packets: [response])
    }

    private func handleCommand(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let function = UInt8(header.userBytes >> 24)
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)
        let sequence = UInt16(header.userBytes & 0xFFFF)

        logger.debug("ASP command received: func=\(function) session=\(sessionID) seq=\(sequence) tid=\(header.transactionID) bitmap=0x\(header.bitmapOrSeq.hex(2)) from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        if isForeign(datagram) { return }
        guard let session = sessions[sessionID], session.isOnSession(datagram) else {
            logger.warning("Command for unknown session \(sessionID) (or not from its workstation), active sessions: \(Array(sessions.keys))")
            // Send aspSessClosed error (-1077) so client knows to reconnect
            // aspSessClosed (-1077)
            let errorResponse = ATPPacketBuilder.responsePacket(
                transactionID: header.transactionID,
                sequenceNumber: 0,
                userBytes: UInt32(bitPattern: -1077),
                payload: Data(),
                endOfMessage: true
            )
            try? await reply(to: datagram, packets: [errorResponse])
            return
        }
        heard(sessionID)

        // Inside AppleTalk, 2nd Ed., Ch. 9 p. 9-25 ("Event: TReq packet received from DDP", Step 1):
        // ONLY check/populate the XO RspCB cache when the request's XO bit is set. An ALO (XO=0)
        // request sharing a colliding TID MUST execute freshly instead of returning a cached XO reply.
        let request: ATPRequest
        switch responders[sessionID, default: ATPResponder(extraHold: .seconds(10))].receive(
            ATPRequest(packet: header, requester: datagramSource(datagram), linkSource: datagram.linkSource)
        ) {
        case .request(let new):
            request = new
        case .repeated(_, let packets):
            logger.debug("Retransmitted request tid=\(header.transactionID): resending \(packets.count) packet(s)")
            try? await reply(to: datagram, packets: packets)
            return
        case nil:
            logger.debug("Retransmitted request tid=\(header.transactionID) still in progress: dropped")
            return
        }

        // Determine if this is a Write command (function 6) vs Command (function 2)
        let isWrite = (function == ASPConstants.functionWrite)

        // For Write, the payload may have a 2-byte CBSize prefix (slice-safe via startIndex).
        var commandPayload = header.payload
        if isWrite && commandPayload.count >= 2 {
            // Skip CBSize prefix (2 bytes)
            let base = commandPayload.startIndex
            let cbSize = Int(commandPayload[base]) << 8 | Int(commandPayload[base + 1])
            if cbSize <= commandPayload.count - 2 {
                commandPayload = commandPayload.subdata(in: (base + 2)..<(base + 2 + cbSize))
            } else {
                // No CBSize prefix (Mac OS 9 style)
                commandPayload = header.payload
            }
        }

        logger.trace("ASP \(isWrite ? "Write" : "Command") session=\(sessionID) seq=\(sequence) payload=\(commandPayload.count) bytes")

        // Queue command for the session to handle
        let queued = await session.queueCommand(
            request, sequence: sequence, payload: commandPayload, isWrite: isWrite
        )
        // Not taken: the Mac's next repeat must count as a new request.
        if !queued { responders[sessionID]?.abandon(request) }
    }

    /// Handle an inbound workstation `SPTickle` (ASP function `5`, ATP ALO, `bitmap = 0x00`).
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 11 pp. 11-9 & 11-34–11-35 (Fig. 11-15) and
    /// System 7.6.1 `.XPP` (`DRVR:40` `0x488..0x4b4`, `0xaa0..0xae2`;
    /// `docs/reverse-engineering/09-appletalk-core-aurp.md` §5.2):
    /// `SPTickle` is an infinite-retry ATP ALO request that expects **NO `TResp`**.
    /// Emitting a `TResp` would complete and terminate the Classic Mac workstation's
    /// infinite-retry Tickle transaction, causing idle mounted volumes to time out after 120 s.
    private func handleTickle(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)

        logger.trace("Tickle from session \(sessionID)")
        // Only refresh the maintenance timer for an open session whose workstation sent the tickle.
        if isForeign(datagram) { return }
        if let session = sessions[sessionID] {
            guard session.isOnSession(datagram) else {
                logger.debug("Tickle for session \(sessionID) not from its workstation: ignored")
                return
            }
            heard(sessionID)
        }
    }

    private func datagramSource(_ datagram: AppleTalkDatagram) -> AppleTalkAddress {
        AppleTalkAddress(network: datagram.sourceNet, node: datagram.sourceNode, socket: datagram.sourceSocket)
    }

    private func handleCloseSession(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)

        logger.debug("CloseSession for session \(sessionID)")
        // Only the workstation that opened the session may close it.
        if isForeign(datagram) { return }
        if let session = sessions[sessionID], !session.isOnSession(datagram) {
            logger.warning("CloseSession for session \(sessionID) from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket), not its workstation: ignored")
            return
        }

        let response = ATPPacketBuilder.responsePacket(
            transactionID: header.transactionID,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data(),
            endOfMessage: true
        )

        try? await reply(to: datagram, packets: [response])

        // Remove session
        if let session = await forget(sessionID) {
            await session.markClosed(.clientClosed)
        }
    }

    // MARK: - WriteContinue Support

    /// Route an incoming ATP `TResp` for a pending `SPWrtContinue` transaction to the owning session,
    /// propagating both `EOM` (`0x10`), `STS` (`0x08`), and the responder's actual ATP source address
    /// so `TRel` is always addressed to `TResp.source` (*Inside AppleTalk, 2nd Ed.*, Ch. 9 p. 9-23).
    private func handleWriteContinueResponse(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let responder = datagramSource(datagram)
        let hasEOM = (header.control & ATPPacketBuilder.endOfMessageBit) != 0
        let hasSTS = (header.control & ATPPacketBuilder.sendTransmissionStatusBit) != 0
        // Find the session that's waiting for this response
        for (_, session) in sessions where session.isOnSession(datagram) {
            if await session.handleWriteContinueResponse(
                transactionID: header.transactionID,
                sequence: header.bitmapOrSeq,
                endOfMessage: hasEOM,
                sendTransmissionStatus: hasSTS,
                responderAddress: responder,
                payload: header.payload
            ) {
                return
            }
        }
    }

    // MARK: - Session Support Methods (called by ASPServerSessionImpl)

    /// Send a command's response (to the request's sender, by direct
    /// reply) and keep it for retransmissions of an exactly-once request
    /// until its TRel arrives.
    func sendResponse(to request: ATPRequest, errorCode: Int32, payload: Data) async throws {
        let transactionID = request.packet.transactionID
        let destination = request.requester
        logger.debug("Sending ASP response: tid=\(transactionID) error=\(errorCode) payloadLen=\(payload.count) to \(destination.network).\(destination.node):\(destination.socket)")
        let packets = Self.responsePackets(transactionID: transactionID, errorCode: errorCode, payload: payload)
        responders[Self.sessionID(of: request)]?.reply(to: request, packets: packets)
        try await reply(to: destination, linkSource: request.linkSource, packets: packets)
        logger.trace("ASP response sent (\(packets.count) packet(s))")
    }

    /// The ATP response packets carrying one ASP command reply (at most
    /// eight of 578 bytes); a larger reply becomes a miscErr reply.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 11 Figs. 11-12 & 11-13 (pp. 11-31, 11-33),
    /// `CmdResult` occupies the 4 ATP `userBytes` in response packet `0` ONLY; subsequent
    /// response packets (`seq = 1..7`) carry `userBytes = 0`.
    static func responsePackets(transactionID: UInt16, errorCode: Int32, payload: Data) -> [Data] {
        guard payload.count <= kATPMaxTransactionPayload else {
            return ATPPacketBuilder.responsePackets(
                transactionID: transactionID, userBytes: UInt32(bitPattern: Int32(-5014)), payload: Data()
            )
        }
        return ATPPacketBuilder.responsePackets(
            transactionID: transactionID, userBytes: UInt32(bitPattern: errorCode), payload: payload
        )
    }

    /// A session's command ended without a response (the session closed).
    func abandon(_ request: ATPRequest) {
        responders[Self.sessionID(of: request)]?.abandon(request)
    }

    /// The session that a Command or Write names in its second user byte (Ch. 11 Figs. 11-12 and 11-13).
    private static func sessionID(of request: ATPRequest) -> UInt8 {
        UInt8((request.packet.userBytes >> 16) & 0xFF)
    }

    /// The ATP bitmap asking for enough response packets to carry `bytes`.
    static func packetBitmap(forBytes bytes: Int) -> UInt8 {
        let packets = min(kATPMaxPacketsPerTransaction, max(1, (bytes + kATPMaxPayloadSize - 1) / kATPMaxPayloadSize))
        return UInt8((1 << packets) - 1)
    }

    /// Sends a WriteContinue request. `transactionID` reuses an earlier one
    /// (a retransmission of an exactly-once request); `bitmap` names the
    /// response packets wanted (the ones still missing on a retry).
    func sendWriteContinue(
        to destination: AppleTalkAddress,
        link: [UInt8]? = nil,
        sessionID: UInt8,
        sequence: UInt16,
        bufferSize: Int,
        transactionID existing: UInt16? = nil,
        bitmap: UInt8? = nil
    ) async throws -> UInt16 {
        let userBytes = UInt32(ASPConstants.functionWriteContinue) << 24 |
                        UInt32(sessionID) << 16 |
                        UInt32(sequence)

        // WriteContinue payload is 2-byte buffer size
        var payload = Data()
        payload.append(UInt8((bufferSize >> 8) & 0xFF))
        payload.append(UInt8(bufferSize & 0xFF))

        let transactionID = existing ?? UInt16.random(in: 1...65535)
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: payload,
            exactlyOnce: true,
            bitmap: bitmap ?? Self.packetBitmap(forBytes: bufferSize)
        )
        try await reply(to: destination, linkSource: link, packets: [packet])

        return transactionID
    }

    /// CloseSess request (ATP ALO) from the server to a workstation.
    private func sendCloseSession(sessionID: UInt8, to session: ASPServerSessionImpl) async {
        let userBytes = UInt32(ASPConstants.functionClose) << 24 | UInt32(sessionID) << 16
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: UInt16.random(in: 1...65535),
            userBytes: userBytes,
            payload: Data(),
            exactlyOnce: false,
            bitmap: ATPPacketBuilder.bitmapSingle
        )
        do {
            try await send(to: session, packets: [packet])
        } catch {
            logger.debug("CloseSess to session \(sessionID) failed: \(error)")
        }
    }

    /// Tickle (ATP ALO, `bitmap = 0x00`) from the server to a workstation's WSS.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 11 p. 11-35 and System 7.6.1 `.XPP` (`DRVR:40`
    /// `0x488..0x4b4`; `docs/reverse-engineering/09-appletalk-core-aurp.md` §5.2), `SPTickle`
    /// MUST carry `bitmap = 0x00` (`numOfBuffs = 0`) because no `TResp` is ever expected.
    private func sendTickle(sessionID: UInt8, to session: ASPServerSessionImpl) async {
        let userBytes = UInt32(ASPConstants.functionTickle) << 24 | UInt32(sessionID) << 16
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: UInt16.random(in: 1...65535),
            userBytes: userBytes,
            payload: Data(),
            exactlyOnce: false,
            bitmap: ATPPacketBuilder.bitmapNone
        )
        do {
            try await send(to: session, packets: [packet])
        } catch {
            logger.debug("Tickle to session \(sessionID) failed: \(error)")
        }
    }

    /// SPAttention (Inside AppleTalk 11-36): an ATP ALO request with
    /// function Attention, the session ID and the 2-byte attention code, to
    /// the session's WSS; the workstation acknowledges with AttentionReply.
    /// Sent up to `attempts` times, `interval` apart; true once acknowledged.
    public func sendAttention(
        sessionID: UInt8, code: UInt16, attempts: Int = 4, interval: Duration = .seconds(1)
    ) async -> Bool {
        guard code != 0, let session = sessions[sessionID] else { return false }
        let userBytes = UInt32(ASPConstants.functionAttention) << 24 | UInt32(sessionID) << 16 | UInt32(code)
        let transactionID = UInt16.random(in: 1...65535)
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: Data(),
            exactlyOnce: false,
            bitmap: ATPPacketBuilder.bitmapSingle
        )
        for _ in 0..<max(1, attempts) {
            guard sessions[sessionID] != nil, isRunning else { return false }
            do {
                try await send(to: session, packets: [packet])
            } catch {
                logger.debug("Attention to session \(sessionID) failed: \(error)")
                return false
            }
            let timeout = Task { [weak self] in
                try? await Task.sleep(for: interval)
                await self?.attentionTimedOut(transactionID)
            }
            let acknowledged = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                attentionWaiters[transactionID] = (sessionID, continuation)
            }
            timeout.cancel()
            if acknowledged { return true }
        }
        return false
    }

    private func attentionTimedOut(_ transactionID: UInt16) {
        attentionWaiters.removeValue(forKey: transactionID)?.waiter.resume(returning: false)
    }

    /// The open sessions' IDs.
    public var sessionIDs: [UInt8] { sessions.keys.sorted() }

    /// ATP TRel: tells the responder of an exactly-once transaction that
    /// its response arrived, so it can drop it instead of holding it until
    /// its release timer (30 seconds on a classic Mac) runs out.
    func sendRelease(to destination: AppleTalkAddress, link: [UInt8]? = nil, transactionID: UInt16) async throws {
        let packet = ATPPacketBuilder.releasePacket(transactionID: transactionID)
        try await reply(to: destination, linkSource: link, packets: [packet])
    }

    // MARK: - Helpers

    private func allocateSessionID() -> UInt8 {
        let startID = nextSessionID
        repeat {
            let id = nextSessionID
            nextSessionID = nextSessionID &+ 1
            if nextSessionID == 0 { nextSessionID = 1 }

            if sessions[id] == nil, !reservedSessionIDs.contains(id) {
                return id
            }
        } while nextSessionID != startID

        return 0  // No available IDs
    }
}
