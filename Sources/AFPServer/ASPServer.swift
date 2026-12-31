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

enum ASPServerError: Error {
    case sessionClosed
    case noTransaction
    case timeout
}

// MARK: - ATP Constants

enum ATPConstants {
    static let protocolType: UInt8 = 0x03
    static let headerSize = 8
    static let requestControl: UInt8 = 0x40
    static let responseControl: UInt8 = 0x80
    static let releaseControl: UInt8 = 0xC0
    static let controlMask: UInt8 = 0xC0
    static let exactlyOnceBit: UInt8 = 0x20
    static let endOfMessageBit: UInt8 = 0x10
    /// ATP Send Transmission Status (`STS`, bit 3 = `0x08`) — *Inside AppleTalk, 2nd Ed.*,
    /// Ch. 9 p. 9-12 & Fig. 9-4 (p. 9-19): responder requests an immediate `TReq` resend with
    /// the requester's updated bitmap so buffer-constrained responders do not wait for timeout.
    static let sendTransmissionStatusBit: UInt8 = 0x08
    static let bitmapNone: UInt8 = 0x00
    static let bitmapSingle: UInt8 = 0x01

    static func requestControl(exactlyOnce: Bool) -> UInt8 {
        requestControl | (exactlyOnce ? exactlyOnceBit : 0)
    }
}

// MARK: - ASP Constants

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
}

// MARK: - ATP Header

struct ATPHeader {
    let control: UInt8
    let bitmapOrSeq: UInt8
    let transactionID: UInt16
    let userBytes: UInt32
    let payload: Data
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

/// Build an ATP response packet with sequence number
func buildATPResponse(transactionID: UInt16, userBytes: UInt32, payload: Data, sequence: UInt8, endOfMessage: Bool) -> Data {
    var control = ATPConstants.responseControl
    if endOfMessage {
        control |= ATPConstants.endOfMessageBit
    }

    var header = Data(capacity: ATPConstants.headerSize + payload.count)
    header.append(control)
    header.append(sequence)
    header.append(UInt8((transactionID >> 8) & 0xFF))
    header.append(UInt8(transactionID & 0xFF))
    header.append(UInt8((userBytes >> 24) & 0xFF))
    header.append(UInt8((userBytes >> 16) & 0xFF))
    header.append(UInt8((userBytes >> 8) & 0xFF))
    header.append(UInt8(userBytes & 0xFF))
    header.append(payload)
    return header
}

// MARK: - OpenSession Cache Types (for ATP retransmission deduplication)

struct OpenSessionCacheKey: Hashable {
    let sourceNetwork: UInt16
    let sourceNode: UInt8
    let sourceSocket: UInt8
    let transactionID: UInt16
}

struct OpenSessionCacheEntry {
    let responseUserBytes: UInt32
    let sessionID: UInt8
    let timestamp: Date
}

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
struct XOResponse {
    var packets: [Data]
    let stored: ContinuousClock.Instant
}

struct XOKey: Hashable {
    let network: UInt16
    let node: UInt8
    let socket: UInt8
    let transactionID: UInt16
}

/// ASP server for AppleTalk (EtherTalk) connections
public actor ASPServer: AFPServerTransport {
    private let logger = Logger(label: "com.codebutler.aftertalk.aspserver")

    public let serverName: String
    private let io: any AppleTalkDatagramIO
    private let localAddress: AppleTalkAddress
    /// The socket the server listens on (and answers from): the I/O's own
    /// socket when it is a bound node socket, otherwise 250.
    private let slsSocket: UInt8
    public let timing: ASPServerTiming

    // Session management
    private var sessions: [UInt8: ASPServerSessionImpl] = [:]
    private var lastHeard: [UInt8: ContinuousClock.Instant] = [:]
    private var nextSessionID: UInt8 = 2  // Start at 2 - Mac OS seems to expect this
    private var acceptingSessions = true

    // ATP transaction deduplication for OpenSession
    private var openSessionCache: [OpenSessionCacheKey: OpenSessionCacheEntry] = [:]
    private let cacheExpirySeconds: TimeInterval = 15  // Keep entries for 15 seconds

    /// Exactly-once responses awaiting their TRel, and transactions still
    /// being executed (a retransmission of one is dropped).
    private var xoResponses: [XOKey: XOResponse] = [:]
    private var xoInProgress: Set<XOKey> = []
    /// A classic Mac's ATP release timer is 30 s; kept a little longer.
    static let xoHoldSeconds: Int64 = 40
    static let xoMaxEntries = 256

    /// Attention requests awaiting their AttentionReply, by transaction ID.
    private var attentionWaiters: [UInt16: (sessionID: UInt8, waiter: CheckedContinuation<Bool, Never>)] = [:]
    /// OpenSess requests whose sender is being verified (AARP), by request.
    private var openSessionsVerifying: Set<OpenSessionCacheKey> = []
    /// Session datagrams dropped because they came from a hardware address
    /// other than the one the session is bound to.
    public private(set) var foreignLinkDrops = 0
    /// OpenSess requests refused because the requester's protocol address
    /// answers AARP from another hardware address.
    public private(set) var refusedOpenSessions = 0
    /// OpenSess requests dropped by the verification rate limits.
    public private(set) var verificationsDropped = 0
    private struct VerificationJob {
        let header: ATPHeader
        let datagram: AppleTalkDatagram
        let cacheKey: OpenSessionCacheKey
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

    // NBP registration
    private var registeredNames: [(object: String, type: String, zone: String)] = []
    /// Local AppleTalk zone learned from ZIP `GetNetInfo` during routed address acquisition
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 8 p. 8-14), used to match router-forwarded NBP `LkUp`
    /// requests naming our local zone (e.g. `"ZoneB"`) when entities are registered with `"*"`.
    private let learnedLocalZone: String?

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
        self.io = io

        try await io.open(interface: interface, promiscuous: true)

        let effectiveNetwork: UInt16
        let effectiveNode: UInt8
        let discoveredZone: String?
        if let selfAddr = io as? any AppleTalkSelfAddressingIO,
           let acquired = await selfAddr.acquiredLocalAddress() {
            effectiveNetwork = acquired.network
            effectiveNode = acquired.node
            discoveredZone = nil
        } else if localNode == 0 {
            // Auto-acquire a collision-free local AppleTalk address via ZIP GetNetInfo + AARP
            // probing (Inside AppleTalk, 2nd Ed., Ch. 2 pp. 2-12–2-16 & Ch. 8 p. 8-14).
            // This avoids squatting on 65280.1 (which collides with real Classic Macs on the
            // startup range) and adopts the router's seeded network range on multi-zone networks.
            let (acquired, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: interface,
                io: io,
                replySocket: 0x20,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )
            effectiveNetwork = acquired.network
            effectiveNode = acquired.node
            discoveredZone = discovery.myZone
        } else {
            try await io.setLocalAddress(network: network, node: localNode)
            effectiveNetwork = network
            effectiveNode = localNode
            discoveredZone = nil
        }

        let socket = (io as? any AppleTalkBoundSocketIO)?.boundAddress.socket ?? 250
        self.slsSocket = socket
        self.learnedLocalZone = discoveredZone
        self.localAddress = AppleTalkAddress(network: effectiveNetwork, node: effectiveNode, socket: socket)

        logger.info("ASPServer initialized on \(effectiveNetwork).\(effectiveNode):\(socket)")
    }

    public nonisolated var incomingSessions: AsyncStream<any AFPServerSession> {
        sessionStream
    }

    /// Transport classification of this ASP listener (`.localTalk` for TashTalk / LToUDP,
    /// `.etherTalk` for EtherTalk / AURP), used for per-transport UAM policies (`Netatalk #3280`).
    public nonisolated var transportKind: AFPTransportKind {
        io.isNonExtendedLocalTalk ? .localTalk : .etherTalk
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

    /// Register a name for NBP advertisement
    public func registerNBP(object: String, type: String = "AFPServer", zone: String = "*") {
        registeredNames.append((object: object, type: type, zone: zone))
        // On a node socket the node's NBP process answers lookups (and sees
        // them: they are addressed to socket 2, not to us).
        if let registrar = io as? any AppleTalkNameRegistering {
            do {
                try registrar.registerNBPName(
                    object: NBPNameMatcher.fitted(object), type: NBPNameMatcher.fitted(type), zone: NBPNameMatcher.fitted(zone)
                )
            } catch {
                logger.error("NBP registration of \(object):\(type)@\(zone) failed: \(error)")
            }
        }
        logger.info("Registered NBP name: \(object):\(type)@\(zone)")
    }

    public func startListening() async throws {
        guard !isRunning else { return }
        isRunning = true

        // Start our packet handler loop
        readTask = Task { await self.runServerLoop() }
        maintenanceTask = Task { await self.runMaintenance() }

        logger.info("ASPServer started listening on \(localAddress.network).\(localAddress.node):\(localAddress.socket)")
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

        await io.close()

        sessionContinuation.finish()
        logger.info("ASPServer stopped")
    }

    public func handleGetStatus() async throws -> Data {
        return serverInfoPayload
    }

    // MARK: - Server Loop

    private func runServerLoop() async {
        while isRunning && !Task.isCancelled {
            do {
                if let datagram = try await io.readDDP() {
                    await handleDatagram(datagram)
                }
            } catch {
                if !Task.isCancelled {
                    logger.error("Read error: \(error)")
                }
                // A closed IO fails every read: stop instead of spinning.
                if let ioError = error as? AppleTalkIOError, ioError == .deviceClosed || ioError == .deviceNotOpen {
                    isRunning = false
                    sessionContinuation.finish()
                    return
                }
            }
        }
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

    func maintainSessions() async {
        let now = ContinuousClock.now
        pruneXOResponses(now: now)
        for (sessionID, session) in sessions.sorted(by: { $0.key < $1.key }) {
            let heard = lastHeard[sessionID] ?? now
            if now - heard > timing.maintenanceTimeout {
                logger.info("Session \(sessionID): nothing heard for \(now - heard), closing")
                await forget(sessionID)
                await session.markClosed(.timedOut)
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
        if let link = session.link, let socket = io as? AppleTalkSocket,
           lastTrustRenewal[sessionID].map({ now - $0 > .seconds(30) }) ?? true {
            lastTrustRenewal[sessionID] = now
            let owner = session.workstationSocket
            Task { await socket.ownerHeard(owner, mac: link) }
        }
    }
    private var lastTrustRenewal: [UInt8: ContinuousClock.Instant] = [:]
    /// A Mac opens one session per server; more are left behind by restarts.
    private static let maxSessionsPerNode = 32
    /// Session IDs being opened (held across an await in OpenSess).
    private var reservedSessionIDs: Set<UInt8> = []

    /// Drop a session's state and unpin its binding.
    @discardableResult
    private func forget(_ sessionID: UInt8) async -> ASPServerSessionImpl? {
        lastHeard.removeValue(forKey: sessionID)
        lastTrustRenewal.removeValue(forKey: sessionID)
        guard let session = sessions.removeValue(forKey: sessionID) else { return nil }
        let workstation0 = session.workstationSocket
        xoResponses = xoResponses.filter { $0.key.node != workstation0.node || $0.key.network != workstation0.network }
        // A request cut off by the close never completes; left here, a later one with the same
        // transaction ID would be taken for its retransmission and dropped.
        xoInProgress = xoInProgress.filter { $0.node != workstation0.node || $0.network != workstation0.network }
        if session.link != nil, let verifier = io as? any AppleTalkLinkVerifying {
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
        // Handle NBP packets (DDP type 2) - for Chooser discovery
        if datagram.protocolType == DDPConstants.protocolNBP {
            await handleNBPPacket(datagram)
            return
        }

        // Handle AEP packets (DDP type 4) - Echo Protocol for connectivity tests
        if datagram.protocolType == 4 && datagram.destinationSocket == 4 {
            await handleEchoPacket(datagram)
            return
        }

        // Log packets at trace level
        logger.trace("Datagram: type=\(datagram.protocolType) to socket=\(datagram.destinationSocket) from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        // Only handle ATP packets to our SLS socket
        guard datagram.protocolType == ATPConstants.protocolType, datagram.destinationSocket == slsSocket else {
            if datagram.protocolType == ATPConstants.protocolType {
                logger.debug("ATP packet to wrong socket: dest=\(datagram.destinationSocket), expected=\(slsSocket)")
            }
            return
        }

        guard let header = parseATPHeader(datagram.payload) else {
            logger.warning("Failed to parse ATP header from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")
            return
        }

        let controlType = header.control & ATPConstants.controlMask

        // Check if it's a request
        guard controlType == ATPConstants.requestControl else {
            if isForeign(datagram) { return }
            if controlType == ATPConstants.responseControl {
                heardFrom(datagram)
                if let entry = attentionWaiters[header.transactionID],
                   let session = sessions[entry.sessionID], session.isOnSession(datagram) {
                    attentionWaiters.removeValue(forKey: header.transactionID)
                    entry.waiter.resume(returning: true)
                    return
                }
                await handleWriteContinueResponse(header: header, from: datagram)
            } else if controlType == ATPConstants.releaseControl {
                heardFrom(datagram)
                // TRel: the requester has the response; drop what was kept for it.
                let key = XOKey(
                    network: datagram.sourceNet, node: datagram.sourceNode, socket: datagram.sourceSocket,
                    transactionID: header.transactionID
                )
                xoResponses.removeValue(forKey: key)
                openSessionCache.removeValue(forKey: OpenSessionCacheKey(
                    sourceNetwork: datagram.sourceNet, sourceNode: datagram.sourceNode,
                    sourceSocket: datagram.sourceSocket, transactionID: header.transactionID
                ))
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
        if let direct = io as? any AppleTalkDirectReplying {
            try await direct.sendDDPReplies(
                destination: destination, protocolType: ATPConstants.protocolType, payloads: packets,
                replyingTo: linkSource
            )
        } else {
            try await sendDDPBatch(to: destination, payloads: packets)
        }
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

        // Clean up expired cache entries
        cleanupOpenSessionCache()

        // Check if this is a retransmission (same source + transaction ID)
        let cacheKey = OpenSessionCacheKey(
            sourceNetwork: datagram.sourceNet,
            sourceNode: datagram.sourceNode,
            sourceSocket: datagram.sourceSocket,
            transactionID: header.transactionID
        )

        if let cached = openSessionCache[cacheKey] {
            // Retransmission - send the same response without allocating a new session
            logger.debug("OpenSession retransmission detected (tid=\(header.transactionID)), resending cached response for session \(cached.sessionID)")

            let response = buildATPResponse(
                transactionID: header.transactionID,
                userBytes: cached.responseUserBytes,
                payload: Data(),
                sequence: 0,
                endOfMessage: true
            )

            try? await reply(to: datagram, packets: [response])
            return
        }

        guard acceptingSessions else {
            // aspServerBusy: the server is going away.
            await sendOpenSessionError(transactionID: header.transactionID, to: datagram, errorCode: -1071)
            return
        }

        // Who is asking? The requester's protocol address must answer AARP
        // from the hardware address this OpenSess came from; the session is
        // then bound to that hardware address. Verified off the read loop.
        if let link = datagram.linkSource, let verifier = io as? any AppleTalkLinkVerifying {
            // A retransmission (ATP retry, same TID) attaches to the pending
            // verification; a second OpenSess from a hardware address that
            // already has one pending gets no new slot.
            guard !openSessionsVerifying.contains(cacheKey) else { return }
            guard !runningVerifications.contains(link), verificationQueue[link] == nil else {
                verificationsDropped += 1
                return
            }
            let requester = AppleTalkAddress(network: datagram.sourceNet, node: datagram.sourceNode, socket: 0)
            // Already trusted as an answer for this MAC: no request needed.
            if await verifier.isTrustedBinding(requester, expected: link) {
                // Re-checked after the await: a retransmission may have
                // been taken meanwhile.
                guard !openSessionsVerifying.contains(cacheKey), openSessionCache[cacheKey] == nil else { return }
                openSessionsVerifying.insert(cacheKey)
                await openVerifiedSession(header: header, from: datagram, cacheKey: cacheKey, verified: true)
                return
            }
            guard !openSessionsVerifying.contains(cacheKey), !runningVerifications.contains(link), verificationQueue[link] == nil else {
                return
            }
            if verificationQueue.count >= Self.maxQueuedVerifications, let oldest = verificationOrder.first {
                verificationOrder.removeFirst()
                if let evicted = verificationQueue.removeValue(forKey: oldest) {
                    openSessionsVerifying.remove(evicted.cacheKey)
                }
                verificationsDropped += 1
            }
            openSessionsVerifying.insert(cacheKey)
            verificationQueue[link] = VerificationJob(header: header, datagram: datagram, cacheKey: cacheKey, requester: requester)
            verificationOrder.append(link)
            startVerifications(verifier)
            return
        }
        await openVerifiedSession(header: header, from: datagram, cacheKey: cacheKey, verified: true)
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
        await openVerifiedSession(header: job.header, from: job.datagram, cacheKey: job.cacheKey, verified: verified)
        startVerifications(verifier)
    }

    private func openVerifiedSession(header: ATPHeader, from datagram: AppleTalkDatagram, cacheKey: OpenSessionCacheKey, verified: Bool) async {
        openSessionsVerifying.remove(cacheKey)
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
        // Allocate session ID
        let sessionID = held < Self.maxSessionsPerNode ? allocateSessionID() : 0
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
        let verifier = datagram.linkSource == nil ? nil : io as? any AppleTalkLinkVerifying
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
            server: self
        )
        sessions[sessionID] = session
        lastHeard[sessionID] = .now

        // Send OpenSession response: SSS (byte 0), SessionID (byte 1), Error (bytes 2-3)
        let responseUserBytes: UInt32 = UInt32(slsSocket) << 24 | UInt32(sessionID) << 16 | 0

        // Cache the response for retransmission handling
        openSessionCache[cacheKey] = OpenSessionCacheEntry(
            responseUserBytes: responseUserBytes,
            sessionID: sessionID,
            timestamp: Date()
        )

        logger.debug("OpenSession response: SSS=\(slsSocket) sessionID=\(sessionID) tid=\(header.transactionID) -> \(clientAddress.network).\(clientAddress.node)")

        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: responseUserBytes,
            payload: Data(),
            sequence: 0,
            endOfMessage: true
        )

        do {
            try await reply(to: datagram, packets: [response])
            // Closed meanwhile (the server stopping): nothing to hand on.
            guard sessions[sessionID] === session else { return }
            logger.info("Session \(sessionID) opened for client \(clientAddress.node):\(clientAddress.socket)")

            // Yield the session
            sessionContinuation.yield(session)
        } catch {
            logger.error("Failed to send OpenSession response: \(error)")
            await forget(sessionID)
            openSessionCache.removeValue(forKey: cacheKey)
        }
    }

    private func cleanupOpenSessionCache() {
        let now = Date()
        openSessionCache = openSessionCache.filter { (_, entry) in
            now.timeIntervalSince(entry.timestamp) < cacheExpirySeconds
        }
    }

    private func sendOpenSessionError(transactionID: UInt16, to datagram: AppleTalkDatagram, errorCode: Int16) async {
        let responseUserBytes: UInt32 = UInt32(UInt16(bitPattern: errorCode))
        let response = buildATPResponse(
            transactionID: transactionID,
            userBytes: responseUserBytes,
            payload: Data(),
            sequence: 0,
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
            let errorResponse = buildATPResponse(
                transactionID: header.transactionID,
                userBytes: UInt32(bitPattern: -1077),  // aspSessClosed
                payload: Data(),
                sequence: 0,
                endOfMessage: true
            )
            try? await reply(to: datagram, packets: [errorResponse])
            return
        }
        heard(sessionID)

        // Inside AppleTalk, 2nd Ed., Ch. 9 p. 9-25 ("Event: TReq packet received from DDP", Step 1):
        // ONLY check/populate the XO RspCB cache when the request's XO bit is set. An ALO (XO=0)
        // request sharing a colliding TID MUST execute freshly instead of returning a cached XO reply.
        let isXO = (header.control & ATPConstants.exactlyOnceBit) != 0
        let key = XOKey(
            network: datagram.sourceNet, node: datagram.sourceNode, socket: datagram.sourceSocket,
            transactionID: header.transactionID
        )
        if isXO {
            if let kept = xoResponses[key] {
                let wanted = header.bitmapOrSeq
                let resend = kept.packets.enumerated().filter { wanted & (1 << UInt8(min($0.offset, 7))) != 0 }.map(\.element)
                logger.debug("Retransmitted request tid=\(header.transactionID): resending \(resend.count) packet(s)")
                try? await reply(to: datagram, packets: resend.isEmpty ? kept.packets : resend)
                return
            }
            if xoInProgress.contains(key) {
                logger.debug("Retransmitted request tid=\(header.transactionID) still in progress: dropped")
                return
            }
            xoInProgress.insert(key)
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
        let source = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        await session.queueCommand(
            transactionID: header.transactionID,
            sequence: sequence,
            payload: commandPayload,
            isWrite: isWrite,
            source: source,
            linkSource: datagram.linkSource,
            exactlyOnce: isXO
        )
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

        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: 0,
            payload: Data(),
            sequence: 0,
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
        let hasEOM = (header.control & ATPConstants.endOfMessageBit) != 0
        let hasSTS = (header.control & ATPConstants.sendTransmissionStatusBit) != 0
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

    // MARK: - AEP (Echo Protocol) Support

    private func handleEchoPacket(_ datagram: AppleTalkDatagram) async {
        guard datagram.destinationSocket == AEPConstants.echoerSocket,
              datagram.sourceNode != 0, datagram.sourceNode != 0xFF,
              datagram.sourceSocket != 0, datagram.sourceSocket != 0xFF,
              let reply = AEPPacketBuilder.buildReplyFromRequest(datagram.payload) else {
            return  // Only respond to valid echo requests addressed to socket 4
        }

        logger.debug("AEP Echo request from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket) (\(datagram.payload.count) bytes)")

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        do {
            try await io.sendDDP(
                destination: destination,
                sourceSocket: AEPConstants.echoerSocket,
                protocolType: AEPConstants.protocolType,
                payload: reply
            )
        } catch {
            logger.error("Failed to send AEP reply: \(error)")
        }
    }

    // MARK: - NBP Support

    private func handleNBPPacket(_ datagram: AppleTalkDatagram) async {
        // Parse as lookup request, sent directly or passed on by a router
        guard let (nbpID, requestTuple, isForwarded) = NBPParser.parseAnswerableLookup(datagram.payload) else {
            return
        }

        logger.debug("NBP lookup: object='\(requestTuple.object)' type='\(requestTuple.type)' zone='\(requestTuple.zone)' from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        let localZone: String?
        let isNonExtendedTransport = io.isNonExtendedLocalTalk
        if let learnedLocalZone, !learnedLocalZone.isEmpty {
            localZone = learnedLocalZone
        } else if let selfAddrIO = io as? any AppleTalkSelfAddressingIO,
                  let transportZone = await selfAddrIO.localZoneName(),
                  !transportZone.isEmpty {
            localZone = transportZone
        } else if let localService = io as? LocalAppleTalkService {
            localZone = await localService.activeRouter?.defaultZone
        } else {
            localZone = nil
        }

        // Refresh network number if a self-addressing LocalTalk transport learned its seeded
        // network number from router RTMP broadcasts after ASPServer initialization.
        let replyAddress: AppleTalkAddress
        if let selfAddrIO = io as? any AppleTalkSelfAddressingIO,
           let live = await selfAddrIO.acquiredLocalAddress(),
           live.network != 0 {
            replyAddress = AppleTalkAddress(network: live.network, node: live.node, socket: slsSocket)
        } else {
            replyAddress = localAddress
        }

        // Check if any of our registered names match
        var matchingTuples: [NBPTuple] = []

        for (regObject, regType, regZone) in registeredNames {
            // A router has already picked the zone of a forwarded request, and an entity in "this
            // zone" may not know that zone's name yet.
            let zoneMatched = isNonExtendedTransport
                || (isForwarded && (regZone.isEmpty || regZone == "*"))
                || AppleTalkNameCodec.matchesNBPZone(pattern: requestTuple.zone, entityZone: regZone, localZone: localZone)
            if AppleTalkNameCodec.matchesNBPField(pattern: requestTuple.object, value: regObject) &&
               AppleTalkNameCodec.matchesNBPField(pattern: requestTuple.type, value: regType) &&
               zoneMatched {
                let tuple = NBPTuple(
                    network: replyAddress.network,
                    node: replyAddress.node,
                    socket: slsSocket,  // AFP server socket
                    object: regObject,
                    type: regType,
                    zone: "*"  // Inside AppleTalk Ch. 7 p. 7-17
                )
                matchingTuples.append(tuple)
                logger.debug("NBP match found: \(regObject):\(regType)@\(regZone)")
            }
        }

        if !matchingTuples.isEmpty {
            // Inside AppleTalk Ch. 8 p. 8-20: reply to the NBP tuple's requester address
            // (not the incoming DDP source, which is the router on a routed network).
            guard let replyTarget = NBPParser.replyAddress(for: requestTuple, in: datagram) else { return }
            let isDirectLocalRequester = (replyTarget.network == datagram.sourceNet || replyTarget.network == 0)
                && replyTarget.node == datagram.sourceNode
            await sendNBPReply(
                to: replyTarget, id: nbpID, tuples: matchingTuples,
                linkSource: isDirectLocalRequester ? datagram.linkSource : nil
            )
        }
    }

    private func sendNBPReply(
        to destination: AppleTalkAddress, id: UInt8, tuples: [NBPTuple], linkSource: [UInt8]?
    ) async {
        logger.debug("Sending NBP reply to \(destination.network).\(destination.node):\(destination.socket) with \(tuples.count) tuple(s)")

        // Each packet holds at most 15 tuples and 586 bytes (Ch. 7 p. 7-15 & Ch. 4 p. 4-13).
        for packet in NBPBuilder.lookupReplyPackets(id: id, tuples: tuples) {
            do {
                // Reply from the NIS socket (2).
                if let local = io as? LocalAppleTalkService, let linkSource {
                    try await local.sendDDP(
                        destination: destination,
                        sourceSocket: NBPConstants.nisSocket,
                        protocolType: DDPConstants.protocolNBP,
                        payload: packet,
                        replyingTo: linkSource
                    )
                } else {
                    try await io.sendDDP(
                        destination: destination,
                        sourceSocket: NBPConstants.nisSocket,
                        protocolType: DDPConstants.protocolNBP,
                        payload: packet
                    )
                }
            } catch {
                logger.error("Failed to send NBP reply: \(error)")
            }
        }
    }

    // MARK: - Session Support Methods (called by ASPServerSessionImpl)

    /// Send a command's response (to the request's sender, by direct
    /// reply) and keep it for retransmissions of an exactly-once request
    /// until its TRel arrives.
    func sendResponse(
        to destination: AppleTalkAddress,
        linkSource: [UInt8]?,
        transactionID: UInt16,
        exactlyOnce: Bool,
        errorCode: Int32,
        payload: Data
    ) async throws {
        logger.debug("Sending ASP response: tid=\(transactionID) error=\(errorCode) payloadLen=\(payload.count) to \(destination.network).\(destination.node):\(destination.socket)")
        let key = XOKey(network: destination.network, node: destination.node, socket: destination.socket, transactionID: transactionID)
        xoInProgress.remove(key)
        let packets = Self.responsePackets(transactionID: transactionID, errorCode: errorCode, payload: payload)
        if exactlyOnce {
            if xoResponses.count >= Self.xoMaxEntries { pruneXOResponses(now: .now, force: true) }
            xoResponses[key] = XOResponse(packets: packets, stored: .now)
        }
        try await reply(to: destination, linkSource: linkSource, packets: packets)
        logger.trace("ASP response sent (\(packets.count) packet(s))")
    }

    /// The ATP response packets carrying one ASP command reply (at most
    /// eight of 578 bytes); a larger reply becomes a miscErr reply.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 11 Figs. 11-12 & 11-13 (pp. 11-31, 11-33),
    /// `CmdResult` occupies the 4 ATP `userBytes` in response packet `0` ONLY; subsequent
    /// response packets (`seq = 1..7`) carry `userBytes = 0`.
    static func responsePackets(transactionID: UInt16, errorCode: Int32, payload: Data) -> [Data] {
        let packetCount = max(1, (payload.count + kATPMaxPayloadSize - 1) / kATPMaxPayloadSize)
        guard packetCount <= kATPMaxPacketsPerTransaction else {
            return [buildATPResponse(
                transactionID: transactionID, userBytes: UInt32(bitPattern: Int32(-5014)), payload: Data(),
                sequence: 0, endOfMessage: true
            )]
        }
        let cmdResultUserBytes = UInt32(bitPattern: errorCode)
        return (0..<packetCount).map { seq in
            let start = payload.startIndex + seq * kATPMaxPayloadSize
            let end = min(start + kATPMaxPayloadSize, payload.endIndex)
            return buildATPResponse(
                transactionID: transactionID,
                userBytes: seq == 0 ? cmdResultUserBytes : 0,
                payload: payload.subdata(in: start..<end),
                sequence: UInt8(seq),
                endOfMessage: seq == packetCount - 1
            )
        }
    }

    private func pruneXOResponses(now: ContinuousClock.Instant, force: Bool = false) {
        let hold = Duration.seconds(Self.xoHoldSeconds)
        xoResponses = xoResponses.filter { now - $0.value.stored < hold }
        if force, xoResponses.count >= Self.xoMaxEntries {
            // Keep the newest half.
            let keep = xoResponses.sorted { $0.value.stored > $1.value.stored }.prefix(Self.xoMaxEntries / 2)
            xoResponses = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }

    /// A session's command ended without a response (the session closed).
    func forgetTransaction(source: AppleTalkAddress, transactionID: UInt16) {
        xoInProgress.remove(XOKey(network: source.network, node: source.node, socket: source.socket, transactionID: transactionID))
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
        let packet = Self.requestPacket(
            transactionID: transactionID, userBytes: userBytes, exactlyOnce: true,
            bitmap: bitmap ?? Self.packetBitmap(forBytes: bufferSize), payload: payload
        )
        try await reply(to: destination, linkSource: link, packets: [packet])

        return transactionID
    }

    static func requestPacket(transactionID: UInt16, userBytes: UInt32, exactlyOnce: Bool, bitmap: UInt8, payload: Data = Data()) -> Data {
        var packet = Data()
        packet.append(ATPConstants.requestControl(exactlyOnce: exactlyOnce))
        packet.append(bitmap)
        packet.append(UInt8((transactionID >> 8) & 0xFF))
        packet.append(UInt8(transactionID & 0xFF))
        packet.append(UInt8((userBytes >> 24) & 0xFF))
        packet.append(UInt8((userBytes >> 16) & 0xFF))
        packet.append(UInt8((userBytes >> 8) & 0xFF))
        packet.append(UInt8(userBytes & 0xFF))
        packet.append(payload)
        return packet
    }

    /// CloseSess request (ATP ALO) from the server to a workstation.
    private func sendCloseSession(sessionID: UInt8, to session: ASPServerSessionImpl) async {
        let userBytes = UInt32(ASPConstants.functionClose) << 24 | UInt32(sessionID) << 16
        let packet = Self.requestPacket(
            transactionID: UInt16.random(in: 1...65535), userBytes: userBytes, exactlyOnce: false,
            bitmap: ATPConstants.bitmapSingle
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
        let packet = Self.requestPacket(
            transactionID: UInt16.random(in: 1...65535), userBytes: userBytes, exactlyOnce: false,
            bitmap: ATPConstants.bitmapNone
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
        let packet = Self.requestPacket(
            transactionID: transactionID, userBytes: userBytes, exactlyOnce: false, bitmap: ATPConstants.bitmapSingle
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
        var packet = Data([ATPConstants.releaseControl, 0])
        packet.append(UInt8((transactionID >> 8) & 0xFF))
        packet.append(UInt8(transactionID & 0xFF))
        packet.append(contentsOf: [0, 0, 0, 0])
        try await reply(to: destination, linkSource: link, packets: [packet])
    }

    // MARK: - Helpers

    private func sendDDP(to destination: AppleTalkAddress, payload: Data) async throws {
        try await io.sendDDP(
            destination: destination,
            sourceSocket: slsSocket,
            protocolType: ATPConstants.protocolType,
            payload: payload
        )
    }

    private func sendDDPBatch(to destination: AppleTalkAddress, payloads: [Data]) async throws {
        try await io.sendDDPBatch(
            destination: destination,
            sourceSocket: slsSocket,
            protocolType: ATPConstants.protocolType,
            payloads: payloads
        )
    }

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

    private func parseATPHeader(_ data: Data) -> ATPHeader? {
        guard data.count >= ATPConstants.headerSize else { return nil }
        let base = data.startIndex
        let control = data[base]
        let bitmapOrSeq = data[base + 1]
        let tid = UInt16(data[base + 2]) << 8 | UInt16(data[base + 3])
        let userBytes = UInt32(data[base + 4]) << 24 | UInt32(data[base + 5]) << 16 | UInt32(data[base + 6]) << 8 | UInt32(data[base + 7])
        let payload = data.subdata(in: (base + 8)..<data.endIndex)
        return ATPHeader(control: control, bitmapOrSeq: bitmapOrSeq, transactionID: tid, userBytes: userBytes, payload: payload)
    }
}

// MARK: - ASP Server Session Implementation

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
    enum WriteContinueWaitResult {
        case complete
        case resendRequested
        case timedOut
    }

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

    struct PendingCommand {
        let transactionID: UInt16
        let sequence: UInt16
        let payload: Data
        let isWrite: Bool
        let source: AppleTalkAddress
        let linkSource: [UInt8]?
        let exactlyOnce: Bool
    }

    /// The workstation's hardware address, bound at OpenSess (verified
    /// through AARP). Nil: intranode, or a link without hardware addresses.
    nonisolated let link: [UInt8]?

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
        server: ASPServer
    ) {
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
            to: transaction.source,
            linkSource: transaction.linkSource,
            transactionID: transaction.transactionID,
            exactlyOnce: transaction.exactlyOnce,
            errorCode: response.errorCode,
            payload: response.payload
        )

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
        try? await server?.sendResponse(
            to: command.source, linkSource: command.linkSource, transactionID: command.transactionID,
            exactlyOnce: command.exactlyOnce, errorCode: drainReply, payload: Data()
        )
    }

    // MARK: - Internal Methods

    func queueCommand(
        transactionID: UInt16,
        sequence: UInt16,
        payload: Data,
        isWrite: Bool,
        source: AppleTalkAddress,
        linkSource: [UInt8]? = nil,
        exactlyOnce: Bool = true
    ) {
        guard !isClosed else { return }
        let cmd = PendingCommand(
            transactionID: transactionID,
            sequence: sequence,
            payload: payload,
            isWrite: isWrite,
            source: source,
            linkSource: linkSource,
            exactlyOnce: exactlyOnce
        )
        if draining {
            Task { await self.answerDraining(cmd) }
            return
        }

        if let continuation = commandContinuation {
            commandContinuation = nil
            continuation.resume(returning: cmd)
        } else if pendingCommands.count < Self.maxPendingCommands {
            pendingCommands.append(cmd)
        } else {
            logger.warning("Session \(sessionID): too many commands waiting; one dropped")
        }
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
            Task { await server?.forgetTransaction(source: pending.source, transactionID: pending.transactionID) }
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
        // Inside AppleTalk Ch. 9 p. 9-23 Step 7: send TRel to the responder's ATP socket
        // (`TResp.source`), falling back to `source` (WSS) only if unavailable.
        let releaseDestination = response.responderAddress ?? source
        try? await server.sendRelease(to: releaseDestination, link: link, transactionID: tid)
        return response.data.prefix(totalSize)
    }
}
