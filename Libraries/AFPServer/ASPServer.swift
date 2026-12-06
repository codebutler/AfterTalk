// ASPServer.swift
// AFPServer
//
// ASP (AppleTalk Session Protocol) server transport for EtherTalk connections.
// Implements Inside AppleTalk Ch. 11 (ASP) & Ch. 9 (ATP) server semantics.

import Foundation
import AppleTalkCore
import Logging

// MARK: - Error Types

public enum ASPServerError: Error, Sendable {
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
    static let version: UInt16 = 0x0100

    static let aspBadVersNum: Int16 = -1066
    static let aspTooManySessions: Int16 = -1074
    static let aspSessClosed: Int32 = -1077
}

// MARK: - ATP Header

struct ATPHeader {
    let control: UInt8
    let bitmapOrSeq: UInt8
    let transactionID: UInt16
    let userBytes: UInt32
    let payload: Data
}

// MARK: - Constants & Helpers

/// Maximum ATP payload size per packet (after 8-byte ATP header)
public let kATPMaxPayloadSize = 578

/// Maximum packets per ATP transaction (bitmap is 8 bits, one per packet)
public let kATPMaxPacketsPerTransaction = 8

/// Maximum total payload per ATP transaction (8 packets × 578 bytes)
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

/// Build an ATP TRel (release) packet
func buildATPRelease(transactionID: UInt16) -> Data {
    var packet = Data(capacity: ATPConstants.headerSize)
    packet.append(ATPConstants.releaseControl)
    packet.append(0)
    packet.append(UInt8((transactionID >> 8) & 0xFF))
    packet.append(UInt8(transactionID & 0xFF))
    packet.append(contentsOf: [0, 0, 0, 0])
    return packet
}

// MARK: - ATP XO Deduplication Cache Keys

struct ATPTransactionKey: Hashable {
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

struct CommandResponseCacheEntry {
    let packets: [Data]
    let timestamp: Date
}

/// ASP server for AppleTalk (EtherTalk) connections
public actor ASPServer: AFPServerTransport {
    private let logger = Logger(label: "com.codebutler.aftertalk.aspserver")

    public nonisolated let serverName: String
    private let io: AppleTalkDatagramIO
    public private(set) var localAddress: AppleTalkAddress
    private let slsSocket: UInt8 = 250  // Server Listening Socket (AFP uses 250)

    // Session management
    private var sessions: [UInt8: ASPServerSessionImpl] = [:]
    private var nextSessionID: UInt8 = 2

    // ATP XO transaction deduplication caches
    private var openSessionCache: [ATPTransactionKey: OpenSessionCacheEntry] = [:]
    private var commandResponseCache: [ATPTransactionKey: CommandResponseCacheEntry] = [:]
    private let cacheExpirySeconds: TimeInterval = 30
    private let maxCommandCacheEntries = 256

    // Server tickle / idle timeout settings (Inside AppleTalk Ch. 11: 30s tickle, 120s timeout)
    private let tickleIntervalSeconds: TimeInterval = 30
    private let sessionTimeoutSeconds: TimeInterval = 120

    // Server info for GetStatus
    private var serverInfoPayload: Data = Data()

    // NBP registration
    private var registeredNames: [(object: String, type: String, zone: String)] = []

    // Session stream and continuation (created together to avoid race)
    private let sessionStream: AsyncStream<any AFPServerSession>
    private let sessionContinuation: AsyncStream<any AFPServerSession>.Continuation

    private var isRunning = false
    private var readTask: Task<Void, Never>?
    private var maintenanceTask: Task<Void, Never>?

    public init(
        name: String,
        interface: String,
        localNode: UInt8? = nil,
        network: UInt16 = 0xFF00,
        ioFactory: (() throws -> AppleTalkDatagramIO)? = nil
    ) async throws {
        self.serverName = name

        let (stream, continuation) = AsyncStream.makeStream(of: (any AFPServerSession).self)
        self.sessionStream = stream
        self.sessionContinuation = continuation

        if let factory = ioFactory {
            self.io = try factory()
        } else {
            self.io = AppleTalkIOAdapter()
        }

        try await io.open(interface: interface, promiscuous: true)

        let acquiredNet: UInt16
        let acquiredNode: UInt8
        if let explicitNode = localNode {
            acquiredNet = network
            acquiredNode = explicitNode
        } else if ioFactory == nil {
            // Probe via AARP to acquire a conflict-free AppleTalk node ID
            let acquired = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
            acquiredNet = acquired.network
            acquiredNode = acquired.node
        } else {
            acquiredNet = network
            acquiredNode = 1
        }

        try await io.setLocalAddress(network: acquiredNet, node: acquiredNode)
        self.localAddress = AppleTalkAddress(network: acquiredNet, node: acquiredNode, socket: slsSocket)

        logger.info("ASPServer initialized on \(acquiredNet).\(acquiredNode):\(slsSocket)")
    }

    public nonisolated var incomingSessions: AsyncStream<any AFPServerSession> {
        sessionStream
    }

    /// Set the server info payload (built by AFPServerCore)
    public func setServerInfo(_ payload: Data) {
        self.serverInfoPayload = payload
    }

    /// Register a name for NBP advertisement
    public func registerNBP(object: String, type: String = "AFPServer", zone: String = "*") {
        registeredNames.append((object: object, type: type, zone: zone))
        logger.info("Registered NBP name: \(object):\(type)@\(zone)")
    }

    public func startListening() async throws {
        guard !isRunning else { return }
        isRunning = true

        readTask = Task { await self.runServerLoop() }
        maintenanceTask = Task { await self.runMaintenanceLoop() }

        logger.info("ASPServer started listening on \(localAddress.network).\(localAddress.node):\(localAddress.socket)")
    }

    public func stopListening() async {
        isRunning = false
        readTask?.cancel()
        readTask = nil
        maintenanceTask?.cancel()
        maintenanceTask = nil

        for (_, session) in sessions {
            await session.close()
        }
        sessions.removeAll()
        openSessionCache.removeAll()
        commandResponseCache.removeAll()

        await io.close()
        sessionContinuation.finish()
        logger.info("ASPServer stopped")
    }

    public func handleGetStatus() async throws -> Data {
        return serverInfoPayload
    }

    // MARK: - Server Loops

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
            }
        }
    }

    /// Periodically send server-side ASP Tickles (every 30s) and reap sessions idle > 120s
    private func runMaintenanceLoop() async {
        let intervalNs = UInt64(tickleIntervalSeconds * 1_000_000_000)
        while isRunning && !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: intervalNs)
            } catch {
                break
            }

            let now = Date()
            cleanupCaches(at: now)

            var expiredSessionIDs: [UInt8] = []
            for (sessionID, session) in sessions {
                let idle = now.timeIntervalSince(await session.lastActivity)
                if idle >= sessionTimeoutSeconds {
                    expiredSessionIDs.append(sessionID)
                } else {
                    await sendTickle(to: session.clientAddress, sessionID: sessionID)
                }
            }

            for sessionID in expiredSessionIDs {
                logger.info("Session \(sessionID) timed out after \(Int(sessionTimeoutSeconds))s of inactivity")
                if let session = sessions.removeValue(forKey: sessionID) {
                    await session.markClosed()
                }
            }
        }
    }

    /// Filter out unicast frames addressed to other AppleTalk nodes when promiscuous mode is enabled
    private func isAddressedToUs(_ datagram: AppleTalkDatagram, allowBroadcast: Bool) -> Bool {
        let netMatches = datagram.destinationNet == 0 || datagram.destinationNet == localAddress.network
        if !netMatches {
            return false
        }
        if datagram.destinationNode == localAddress.node {
            return true
        }
        if allowBroadcast && datagram.destinationNode == 0xFF {
            return true
        }
        return false
    }

    func handleDatagram(_ datagram: AppleTalkDatagram) async {
        // Handle NBP packets (DDP type 2) - broadcast or unicast to us
        if datagram.protocolType == DDPConstants.protocolNBP {
            guard isAddressedToUs(datagram, allowBroadcast: true) else { return }
            await handleNBPPacket(datagram)
            return
        }

        // All other protocols must be addressed specifically to our node (not promiscuously snooped traffic)
        guard isAddressedToUs(datagram, allowBroadcast: false) else {
            return
        }

        // Handle AEP packets (DDP type 4)
        if datagram.protocolType == 4 && datagram.destinationSocket == 4 {
            await handleEchoPacket(datagram)
            return
        }

        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.destinationSocket == slsSocket else {
            return
        }

        guard let header = parseATPHeader(datagram.payload) else {
            logger.warning("Failed to parse ATP header from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")
            return
        }

        let controlType = header.control & ATPConstants.controlMask

        guard controlType == ATPConstants.requestControl else {
            if controlType == ATPConstants.responseControl {
                await handleWriteContinueResponse(header: header, from: datagram)
            } else if controlType == ATPConstants.releaseControl {
                let cacheKey = ATPTransactionKey(
                    sourceNetwork: datagram.sourceNet,
                    sourceNode: datagram.sourceNode,
                    sourceSocket: datagram.sourceSocket,
                    transactionID: header.transactionID
                )
                openSessionCache.removeValue(forKey: cacheKey)
                commandResponseCache.removeValue(forKey: cacheKey)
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

    // MARK: - Request Handlers

    private func handleGetStatusRequest(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: 0,
            payload: serverInfoPayload,
            sequence: 0,
            endOfMessage: true
        )

        do {
            try await sendDDP(to: destination, payload: response)
        } catch {
            logger.error("Failed to send GetStatus response: \(error)")
        }
    }

    private func handleOpenSession(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let wssSocket = UInt8((header.userBytes >> 16) & 0xFF)
        let version = UInt16(header.userBytes & 0xFFFF)

        cleanupCaches(at: Date())

        // Validate ASP version (Inside AppleTalk Ch. 11: must be 0x0100)
        guard version == ASPConstants.version else {
            logger.warning("Rejecting OpenSession with unsupported ASP version 0x\(String(format: "%04X", version))")
            await sendOpenSessionError(
                transactionID: header.transactionID,
                to: datagram,
                errorCode: ASPConstants.aspBadVersNum
            )
            return
        }

        let cacheKey = ATPTransactionKey(
            sourceNetwork: datagram.sourceNet,
            sourceNode: datagram.sourceNode,
            sourceSocket: datagram.sourceSocket,
            transactionID: header.transactionID
        )

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        if let cached = openSessionCache[cacheKey] {
            let response = buildATPResponse(
                transactionID: header.transactionID,
                userBytes: cached.responseUserBytes,
                payload: Data(),
                sequence: 0,
                endOfMessage: true
            )
            try? await sendDDP(to: destination, payload: response)
            return
        }

        let sessionID = allocateSessionID()
        guard sessionID != 0 else {
            await sendOpenSessionError(
                transactionID: header.transactionID,
                to: datagram,
                errorCode: ASPConstants.aspTooManySessions
            )
            return
        }

        let clientAddress = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: wssSocket
        )

        let session = ASPServerSessionImpl(
            sessionID: sessionID,
            clientAddress: clientAddress,
            server: self
        )
        sessions[sessionID] = session

        let responseUserBytes: UInt32 = UInt32(slsSocket) << 24 | UInt32(sessionID) << 16 | 0

        openSessionCache[cacheKey] = OpenSessionCacheEntry(
            responseUserBytes: responseUserBytes,
            sessionID: sessionID,
            timestamp: Date()
        )

        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: responseUserBytes,
            payload: Data(),
            sequence: 0,
            endOfMessage: true
        )

        do {
            try await sendDDP(to: destination, payload: response)
            logger.info("Session \(sessionID) opened for client \(clientAddress.network).\(clientAddress.node):\(clientAddress.socket)")
            sessionContinuation.yield(session)
        } catch {
            logger.error("Failed to send OpenSession response: \(error)")
            sessions.removeValue(forKey: sessionID)
            openSessionCache.removeValue(forKey: cacheKey)
        }
    }

    private func cleanupCaches(at now: Date) {
        openSessionCache = openSessionCache.filter { now.timeIntervalSince($0.value.timestamp) < cacheExpirySeconds }
        commandResponseCache = commandResponseCache.filter { now.timeIntervalSince($0.value.timestamp) < cacheExpirySeconds }
    }

    private func sendOpenSessionError(transactionID: UInt16, to datagram: AppleTalkDatagram, errorCode: Int16) async {
        let responseUserBytes: UInt32 = UInt32(UInt16(bitPattern: errorCode))
        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        let response = buildATPResponse(
            transactionID: transactionID,
            userBytes: responseUserBytes,
            payload: Data(),
            sequence: 0,
            endOfMessage: true
        )

        try? await sendDDP(to: destination, payload: response)
    }

    private func verifySessionPeer(_ session: ASPServerSessionImpl, datagram: AppleTalkDatagram) -> Bool {
        session.clientAddress.network == datagram.sourceNet &&
        session.clientAddress.node == datagram.sourceNode
    }

    private func handleCommand(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let function = UInt8(header.userBytes >> 24)
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)
        let sequence = UInt16(header.userBytes & 0xFFFF)

        let source = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        guard let session = sessions[sessionID] else {
            let errorResponse = buildATPResponse(
                transactionID: header.transactionID,
                userBytes: UInt32(bitPattern: ASPConstants.aspSessClosed),
                payload: Data(),
                sequence: 0,
                endOfMessage: true
            )
            try? await sendDDP(to: source, payload: errorResponse)
            return
        }

        // Prevent cross-node session hijacking
        guard verifySessionPeer(session, datagram: datagram) else {
            logger.warning("Dropping ASP command for session \(sessionID) from mismatched peer \(datagram.sourceNet).\(datagram.sourceNode)")
            return
        }

        await session.touchActivity()

        // ATP Exactly-Once deduplication: if we already sent a response for this TID, resend it without re-executing
        let cacheKey = ATPTransactionKey(
            sourceNetwork: datagram.sourceNet,
            sourceNode: datagram.sourceNode,
            sourceSocket: datagram.sourceSocket,
            transactionID: header.transactionID
        )
        if let cached = commandResponseCache[cacheKey] {
            logger.debug("ATP XO retransmission for session \(sessionID) tid=\(header.transactionID); resending cached response")
            try? await sendDDPBatch(to: source, payloads: cached.packets)
            return
        }

        let isWrite = (function == ASPConstants.functionWrite)

        var commandPayload = header.payload
        if isWrite && commandPayload.count >= 2 {
            let cbSize = Int(commandPayload[0]) << 8 | Int(commandPayload[1])
            if cbSize <= commandPayload.count - 2 {
                commandPayload = commandPayload.subdata(in: 2..<(2 + cbSize))
            } else {
                commandPayload = header.payload
            }
        }

        await session.queueCommand(
            transactionID: header.transactionID,
            sequence: sequence,
            payload: commandPayload,
            isWrite: isWrite,
            source: source,
            isExactlyOnce: (header.control & ATPConstants.exactlyOnceBit) != 0
        )
    }

    private func handleTickle(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)

        guard let session = sessions[sessionID],
              verifySessionPeer(session, datagram: datagram) else {
            return
        }

        // Per Inside AppleTalk Ch. 11: ASP Tickle is a one-way ATP TReq (XO=0, bitmap=0).
        // The server MUST NOT reply with a TResp; it simply resets the session inactivity timer.
        await session.touchActivity()
    }

    private func sendTickle(to destination: AppleTalkAddress, sessionID: UInt8) async {
        let userBytes: UInt32 = (UInt32(ASPConstants.functionTickle) << 24) | (UInt32(sessionID) << 16)
        let tid = UInt16.random(in: 1...65535)
        var packet = Data(capacity: ATPConstants.headerSize)
        packet.append(ATPConstants.requestControl(exactlyOnce: false))
        packet.append(0x00)  // bitmap = 0 (no response expected)
        packet.append(UInt8((tid >> 8) & 0xFF))
        packet.append(UInt8(tid & 0xFF))
        packet.append(UInt8((userBytes >> 24) & 0xFF))
        packet.append(UInt8((userBytes >> 16) & 0xFF))
        packet.append(UInt8((userBytes >> 8) & 0xFF))
        packet.append(UInt8(userBytes & 0xFF))
        try? await sendDDP(to: destination, payload: packet)
    }

    private func handleCloseSession(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)

        guard let session = sessions[sessionID] else { return }
        guard verifySessionPeer(session, datagram: datagram) else {
            logger.warning("Dropping CloseSession for session \(sessionID) from mismatched peer \(datagram.sourceNet).\(datagram.sourceNode)")
            return
        }

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: 0,
            payload: Data(),
            sequence: 0,
            endOfMessage: true
        )

        try? await sendDDP(to: destination, payload: response)

        if let removed = sessions.removeValue(forKey: sessionID) {
            await removed.markClosed()
        }
    }

    // MARK: - WriteContinue Support

    private func handleWriteContinueResponse(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let responder = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )
        let isEOM = (header.control & ATPConstants.endOfMessageBit) != 0

        for (_, session) in sessions {
            guard verifySessionPeer(session, datagram: datagram) else { continue }
            if let complete = await session.handleWriteContinuePacket(
                transactionID: header.transactionID,
                sequence: header.bitmapOrSeq,
                isEOM: isEOM,
                payload: header.payload
            ) {
                if complete {
                    // Send ATP TRel to release client's XO transaction buffer
                    let trel = buildATPRelease(transactionID: header.transactionID)
                    try? await sendDDP(to: responder, payload: trel)
                }
                return
            }
        }
    }

    // MARK: - AEP (Echo Protocol) Support

    private func handleEchoPacket(_ datagram: AppleTalkDatagram) async {
        guard datagram.payload.count >= 1, datagram.payload[0] == 1 else {
            return
        }

        var reply = datagram.payload
        reply[0] = 2

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        try? await io.sendDDP(
            destination: destination,
            sourceSocket: 4,
            protocolType: 4,
            payload: reply
        )
    }

    // MARK: - NBP Support

    private func handleNBPPacket(_ datagram: AppleTalkDatagram) async {
        guard let request = NBPParser.parseLookupRequest(datagram.payload) else {
            return
        }

        var matchingTuples: [NBPTuple] = []
        for (regObject, regType, regZone) in registeredNames {
            if nbpMatches(pattern: request.object, value: regObject) &&
               nbpMatches(pattern: request.type, value: regType) &&
               nbpMatches(pattern: request.zone, value: regZone) {
                matchingTuples.append(NBPTuple(
                    network: localAddress.network,
                    node: localAddress.node,
                    socket: slsSocket,
                    object: regObject,
                    type: regType,
                    zone: regZone
                ))
            }
        }

        if !matchingTuples.isEmpty {
            let replyTarget = (request.address.network != 0 || request.address.node != 0)
                ? request.address
                : AppleTalkAddress(
                    network: datagram.sourceNet,
                    node: datagram.sourceNode,
                    socket: datagram.sourceSocket
                )
            await sendNBPReply(to: replyTarget, id: request.id, tuples: matchingTuples)
        }
    }

    private func nbpMatches(pattern: String, value: String) -> Bool {
        if pattern == "=" || pattern == "*" {
            return true
        }
        return pattern.lowercased() == value.lowercased()
    }

    private func sendNBPReply(to destination: AppleTalkAddress, id: UInt8, tuples: [NBPTuple]) async {
        let packet = NBPBuilder.lookupReplyPacket(id: id, tuples: tuples)
        try? await io.sendDDP(
            destination: destination,
            sourceSocket: NBPConstants.nisSocket,
            protocolType: DDPConstants.protocolNBP,
            payload: packet
        )
    }

    // MARK: - Session Support Methods

    func sendResponse(
        to destination: AppleTalkAddress,
        transactionID: UInt16,
        errorCode: Int32,
        payload: Data,
        cacheForXO: Bool
    ) async throws {
        let userBytes = UInt32(bitPattern: errorCode)
        let packetCount = max(1, (payload.count + kATPMaxPayloadSize - 1) / kATPMaxPayloadSize)

        if packetCount > kATPMaxPacketsPerTransaction {
            logger.error("Response too large for ATP: \(payload.count) bytes (max is \(kATPMaxTransactionPayload))")
            let errorResponse = buildATPResponse(
                transactionID: transactionID,
                userBytes: UInt32(bitPattern: Int32(-5014)),
                payload: Data(),
                sequence: 0,
                endOfMessage: true
            )
            try await sendDDP(to: destination, payload: errorResponse)
            return
        }

        var atpPackets: [Data] = []
        atpPackets.reserveCapacity(packetCount)
        for seq in 0..<packetCount {
            let start = seq * kATPMaxPayloadSize
            let end = min(start + kATPMaxPayloadSize, payload.count)
            let chunk = payload.subdata(in: start..<end)
            let isLast = (seq == packetCount - 1)

            // Per Inside AppleTalk Ch. 11: AFP CmdResult goes ONLY in userBytes of seq 0;
            // subsequent packets in a multi-packet reply set userBytes = 0.
            let packetUserBytes: UInt32 = (seq == 0) ? userBytes : 0
            let response = buildATPResponse(
                transactionID: transactionID,
                userBytes: packetUserBytes,
                payload: chunk,
                sequence: UInt8(seq),
                endOfMessage: isLast
            )
            atpPackets.append(response)
        }

        if cacheForXO {
            if commandResponseCache.count >= maxCommandCacheEntries {
                cleanupCaches(at: Date())
                if commandResponseCache.count >= maxCommandCacheEntries {
                    commandResponseCache.removeAll(keepingCapacity: true)
                }
            }
            let key = ATPTransactionKey(
                sourceNetwork: destination.network,
                sourceNode: destination.node,
                sourceSocket: destination.socket,
                transactionID: transactionID
            )
            commandResponseCache[key] = CommandResponseCacheEntry(packets: atpPackets, timestamp: Date())
        }

        try await sendDDPBatch(to: destination, payloads: atpPackets)
    }

    func sendWriteContinue(
        to destination: AppleTalkAddress,
        sessionID: UInt8,
        sequence: UInt16,
        bufferSize: Int
    ) async throws -> UInt16 {
        let clampedSize = max(0, min(bufferSize, kATPMaxTransactionPayload))
        let packetCount = max(1, min(kATPMaxPacketsPerTransaction, (clampedSize + kATPMaxPayloadSize - 1) / kATPMaxPayloadSize))
        let bitmap: UInt8 = packetCount == 8 ? 0xFF : UInt8((1 << packetCount) - 1)

        let userBytes = UInt32(ASPConstants.functionWriteContinue) << 24 |
                        UInt32(sessionID) << 16 |
                        UInt32(sequence)

        var payload = Data(capacity: 2)
        payload.append(UInt8((clampedSize >> 8) & 0xFF))
        payload.append(UInt8(clampedSize & 0xFF))

        let transactionID = UInt16.random(in: 1...65535)

        var packet = Data(capacity: ATPConstants.headerSize + 2)
        packet.append(ATPConstants.requestControl(exactlyOnce: true))
        packet.append(bitmap)
        packet.append(UInt8((transactionID >> 8) & 0xFF))
        packet.append(UInt8(transactionID & 0xFF))
        packet.append(UInt8((userBytes >> 24) & 0xFF))
        packet.append(UInt8((userBytes >> 16) & 0xFF))
        packet.append(UInt8((userBytes >> 8) & 0xFF))
        packet.append(UInt8(userBytes & 0xFF))
        packet.append(payload)

        try await sendDDP(to: destination, payload: packet)
        return transactionID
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
            if sessions[id] == nil {
                return id
            }
        } while nextSessionID != startID
        return 0
    }

    private func parseATPHeader(_ data: Data) -> ATPHeader? {
        guard data.count >= ATPConstants.headerSize else { return nil }
        let base = data.startIndex
        let control = data[base]
        let bitmapOrSeq = data[base + 1]
        let tid = UInt16(data[base + 2]) << 8 | UInt16(data[base + 3])
        let userBytes = UInt32(data[base + 4]) << 24 |
                        UInt32(data[base + 5]) << 16 |
                        UInt32(data[base + 6]) << 8 |
                        UInt32(data[base + 7])
        let payload = Data(data[(base + 8)..<data.endIndex])
        return ATPHeader(control: control, bitmapOrSeq: bitmapOrSeq, transactionID: tid, userBytes: userBytes, payload: payload)
    }
}

// MARK: - ASP Server Session Implementation

actor ASPServerSessionImpl: AFPServerSession {
    private let logger = Logger(label: "com.codebutler.aftertalk.aspsession")

    public nonisolated let sessionID: UInt8
    public nonisolated let clientAddress: AppleTalkAddress
    public nonisolated var clientDescription: String { "\(clientAddress.network).\(clientAddress.node):\(clientAddress.socket)" }

    private weak var server: ASPServer?
    private var isClosed = false
    private(set) var lastActivity: Date = Date()

    // Pending commands queue
    private var pendingCommands: [PendingCommand] = []
    private var commandContinuation: CheckedContinuation<PendingCommand?, Never>?

    // Multi-packet WriteContinue reassembly state
    private struct WriteContinueWaiter {
        let expectedMaxPackets: Int
        var packets: [UInt8: Data] = [:]
        var eomSequence: UInt8? = nil
        let continuation: CheckedContinuation<Data, Error>
    }
    private var writeContinueWaiters: [UInt16: WriteContinueWaiter] = [:]

    struct PendingCommand {
        let transactionID: UInt16
        let sequence: UInt16
        let payload: Data
        let isWrite: Bool
        let source: AppleTalkAddress
        let isExactlyOnce: Bool
    }

    private var currentTransaction: (transactionID: UInt16, source: AppleTalkAddress, isExactlyOnce: Bool, sequence: UInt16)?

    init(sessionID: UInt8, clientAddress: AppleTalkAddress, server: ASPServer) {
        self.sessionID = sessionID
        self.clientAddress = clientAddress
        self.server = server
    }

    func touchActivity() {
        lastActivity = Date()
    }

    public func receiveCommand() async throws -> AFPIncomingCommand {
        while !isClosed {
            if !pendingCommands.isEmpty {
                let cmd = pendingCommands.removeFirst()
                return await processCommand(cmd)
            }

            let command = await withCheckedContinuation { (continuation: CheckedContinuation<PendingCommand?, Never>) in
                if self.isClosed {
                    continuation.resume(returning: nil)
                } else {
                    self.commandContinuation = continuation
                }
            }

            guard let cmd = command else {
                throw ASPServerError.sessionClosed
            }

            return await processCommand(cmd)
        }

        throw ASPServerError.sessionClosed
    }

    private func processCommand(_ cmd: PendingCommand) async -> AFPIncomingCommand {
        let commandCode = cmd.payload.isEmpty ? 0 : cmd.payload[0]
        let afpPayload = cmd.payload

        var writeData: Data? = nil

        if cmd.isWrite || commandCode == 0x21 {
            if afpPayload.count >= 12 {
                let rawReqCount = Int32(bitPattern:
                    UInt32(afpPayload[8]) << 24 |
                    UInt32(afpPayload[9]) << 16 |
                    UInt32(afpPayload[10]) << 8 |
                    UInt32(afpPayload[11])
                )
                if rawReqCount > 0 {
                    writeData = await collectWriteData(
                        sequence: cmd.sequence,
                        totalSize: Int(rawReqCount)
                    )
                }
            }
        }

        currentTransaction = (cmd.transactionID, cmd.source, cmd.isExactlyOnce, cmd.sequence)

        return AFPIncomingCommand(
            commandCode: commandCode,
            payload: afpPayload,
            writeData: writeData
        )
    }

    public func sendResponse(_ response: AFPServerResponse) async throws {
        guard let server = server, let transaction = currentTransaction else {
            throw ASPServerError.noTransaction
        }

        try await server.sendResponse(
            to: transaction.source,
            transactionID: transaction.transactionID,
            errorCode: response.errorCode,
            payload: response.payload,
            cacheForXO: transaction.isExactlyOnce
        )

        currentTransaction = nil
    }

    public func requestWriteData(bufferSize: Int) async throws -> Data {
        guard let server = server, let transaction = currentTransaction else {
            throw ASPServerError.noTransaction
        }

        let clamped = max(1, min(bufferSize, kATPMaxTransactionPayload))
        let expectedMax = max(1, min(kATPMaxPacketsPerTransaction, (clamped + kATPMaxPayloadSize - 1) / kATPMaxPayloadSize))

        // Per Inside AppleTalk Ch. 11: WriteContinue MUST be sent to client's WSS (clientAddress)
        let tid = try await server.sendWriteContinue(
            to: clientAddress,
            sessionID: sessionID,
            sequence: transaction.sequence,
            bufferSize: clamped
        )

        return try await withCheckedThrowingContinuation { continuation in
            if self.isClosed {
                continuation.resume(throwing: ASPServerError.sessionClosed)
            } else {
                writeContinueWaiters[tid] = WriteContinueWaiter(
                    expectedMaxPackets: expectedMax,
                    continuation: continuation
                )
            }
        }
    }

    public func sendAttention(_ flags: UInt16) async throws {
        // Optional ASP Attention notification
    }

    public func close() async {
        markClosed()
    }

    // MARK: - Internal Methods

    func queueCommand(
        transactionID: UInt16,
        sequence: UInt16,
        payload: Data,
        isWrite: Bool,
        source: AppleTalkAddress,
        isExactlyOnce: Bool
    ) {
        guard !isClosed else { return }
        let cmd = PendingCommand(
            transactionID: transactionID,
            sequence: sequence,
            payload: payload,
            isWrite: isWrite,
            source: source,
            isExactlyOnce: isExactlyOnce
        )

        if let continuation = commandContinuation {
            commandContinuation = nil
            continuation.resume(returning: cmd)
        } else {
            pendingCommands.append(cmd)
        }
    }

    /// Reassemble multi-packet ATP TResp chunks for a pending WriteContinue transaction.
    /// Returns `nil` if `transactionID` does not belong to this session, `false` if waiting for more packets,
    /// or `true` when all packets up to EOM have been assembled and delivered.
    func handleWriteContinuePacket(
        transactionID: UInt16,
        sequence: UInt8,
        isEOM: Bool,
        payload: Data
    ) -> Bool? {
        guard var waiter = writeContinueWaiters[transactionID] else {
            return nil
        }

        lastActivity = Date()

        guard Int(sequence) < kATPMaxPacketsPerTransaction else {
            return false
        }

        waiter.packets[sequence] = payload
        if isEOM {
            waiter.eomSequence = sequence
        }

        let targetLastSeq: UInt8?
        if let eom = waiter.eomSequence {
            targetLastSeq = eom
        } else if waiter.packets.count >= waiter.expectedMaxPackets {
            targetLastSeq = UInt8(waiter.expectedMaxPackets - 1)
        } else {
            targetLastSeq = nil
        }

        if let lastSeq = targetLastSeq {
            var allPresent = true
            for seq in 0...lastSeq {
                if waiter.packets[seq] == nil {
                    allPresent = false
                    break
                }
            }

            if allPresent {
                writeContinueWaiters.removeValue(forKey: transactionID)
                var assembled = Data()
                for seq in 0...lastSeq {
                    if let chunk = waiter.packets[seq] {
                        assembled.append(chunk)
                    }
                }
                waiter.continuation.resume(returning: assembled)
                return true
            }
        }

        writeContinueWaiters[transactionID] = waiter
        return false
    }

    func markClosed() {
        isClosed = true
        commandContinuation?.resume(returning: nil)
        commandContinuation = nil

        // Fail every pending WriteContinue waiter so receiveCommand() never leaks a continuation
        let pendingWaiters = writeContinueWaiters
        writeContinueWaiters.removeAll()
        for (_, waiter) in pendingWaiters {
            waiter.continuation.resume(throwing: ASPServerError.sessionClosed)
        }
    }

    // MARK: - Write Data Collection

    private func collectWriteData(sequence: UInt16, totalSize: Int) async -> Data {
        guard let server = server else { return Data() }

        var collected = Data()
        collected.reserveCapacity(min(totalSize, 65536))
        let maxChunkSize = kATPMaxTransactionPayload  // 4624 bytes (8 packets × 578)

        while collected.count < totalSize && !isClosed {
            let remaining = totalSize - collected.count
            let chunkSize = min(remaining, maxChunkSize)
            let expectedMax = max(1, min(kATPMaxPacketsPerTransaction, (chunkSize + kATPMaxPayloadSize - 1) / kATPMaxPayloadSize))

            do {
                // Send WriteContinue to client's WSS (clientAddress) per Inside AppleTalk Ch. 11
                let tid = try await server.sendWriteContinue(
                    to: clientAddress,
                    sessionID: sessionID,
                    sequence: sequence,
                    bufferSize: chunkSize
                )

                let timeoutTask = Task {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    if let waiter = self.writeContinueWaiters.removeValue(forKey: tid) {
                        waiter.continuation.resume(throwing: ASPServerError.timeout)
                    }
                }

                let chunk = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                    if self.isClosed {
                        continuation.resume(throwing: ASPServerError.sessionClosed)
                    } else {
                        self.writeContinueWaiters[tid] = WriteContinueWaiter(
                            expectedMaxPackets: expectedMax,
                            continuation: continuation
                        )
                    }
                }

                timeoutTask.cancel()
                collected.append(chunk)

                if chunk.isEmpty {
                    break
                }
            } catch {
                logger.error("WriteContinue failed: \(error)")
                break
            }
        }

        return collected
    }
}
