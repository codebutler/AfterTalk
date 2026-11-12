// ASPServer.swift
// AFPServer
//
// ASP (AppleTalk Session Protocol) server transport for EtherTalk connections.
// Inverts the ASPClient logic to accept incoming connections.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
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

/// ASP server for AppleTalk (EtherTalk) connections
public actor ASPServer: AFPServerTransport {
    private let logger = Logger(label: "com.codebutler.aftertalk.aspserver")

    public let serverName: String
    private let io: AppleTalkDatagramIO
    private let localAddress: AppleTalkAddress
    private let slsSocket: UInt8 = 250  // Server Listening Socket (AFP uses 250)

    // Session management
    private var sessions: [UInt8: ASPServerSessionImpl] = [:]
    private var nextSessionID: UInt8 = 2  // Start at 2 - Mac OS seems to expect this

    // ATP transaction deduplication for OpenSession
    // Key: (sourceNetwork, sourceNode, transactionID)
    // Value: (responseUserBytes, sessionID, timestamp)
    private var openSessionCache: [OpenSessionCacheKey: OpenSessionCacheEntry] = [:]
    private let cacheExpirySeconds: TimeInterval = 15  // Keep entries for 15 seconds

    // Server info for GetStatus
    private var serverInfoPayload: Data = Data()

    // NBP registration
    private var registeredNames: [(object: String, type: String, zone: String)] = []

    // Session stream and continuation (created together to avoid race)
    private let sessionStream: AsyncStream<any AFPServerSession>
    private let sessionContinuation: AsyncStream<any AFPServerSession>.Continuation

    private var isRunning = false
    private var readTask: Task<Void, Never>?

    public init(
        name: String,
        interface: String,
        localNode: UInt8,
        network: UInt16 = 0xFF00,
        ioFactory: (() throws -> AppleTalkDatagramIO)? = nil
    ) async throws {
        self.serverName = name

        // Create session stream and continuation together - no race condition
        let (stream, continuation) = AsyncStream.makeStream(of: (any AFPServerSession).self)
        self.sessionStream = stream
        self.sessionContinuation = continuation

        if let factory = ioFactory {
            self.io = try factory()
        } else {
            #if os(WASI)
            throw AppleTalkIOError.rawDevicesUnavailable
            #else
            // Use new NIO-based I/O for better performance
            self.io = AppleTalkIOAdapter()
            #endif
        }

        try await io.open(interface: interface, promiscuous: true)
        try await io.setLocalAddress(network: network, node: localNode)

        self.localAddress = AppleTalkAddress(network: network, node: localNode, socket: slsSocket)

        logger.info("ASPServer initialized on \(network).\(localNode):\(slsSocket)")
    }

    public nonisolated var incomingSessions: AsyncStream<any AFPServerSession> {
        sessionStream
    }

    /// Set the server info payload (built by AFPServer)
    public func setServerInfo(_ payload: Data) {
        self.serverInfoPayload = payload
    }

    /// Register a name for NBP advertisement
    public func registerNBP(object: String, type: String = "AFPServer", zone: String = "*") {
        registeredNames.append((object: object, type: type, zone: zone))
        // On a node socket the node's NBP process answers lookups (and sees
        // them: they are addressed to socket 2, not to us).
        if let registrar = io as? AppleTalkNameRegistering {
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

        logger.info("ASPServer started listening on \(localAddress.network).\(localAddress.node):\(localAddress.socket)")
    }

    public func stopListening() async {
        isRunning = false
        readTask?.cancel()
        readTask = nil

        // Close all sessions, telling each workstation (ASP: a server-side
        // close sends CloseSess to the WSS). Best effort, one try: a lost
        // CloseSess leaves the workstation to its session timer.
        for (sessionID, session) in sessions {
            await sendCloseSession(sessionID: sessionID, to: session.workstationSocket)
            await session.close()
        }
        sessions.removeAll()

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
        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.destinationSocket == slsSocket || isSessionSocket(datagram.destinationSocket) else {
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
            // Check if it's a response for a pending WriteContinue
            if controlType == ATPConstants.responseControl {
                await handleWriteContinueResponse(header: header, from: datagram)
            } else if controlType == ATPConstants.releaseControl {
                // Remove cache entry for this transaction (TRel means client got the response)
                let cacheKey = OpenSessionCacheKey(
                    sourceNetwork: datagram.sourceNet,
                    sourceNode: datagram.sourceNode,
                    sourceSocket: datagram.sourceSocket,
                    transactionID: header.transactionID
                )
                openSessionCache.removeValue(forKey: cacheKey)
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

    private func isSessionSocket(_ socket: UInt8) -> Bool {
        // For simplicity, we use SLS for all sessions
        // In a more complete implementation, each session could have its own socket
        return socket == slsSocket
    }

    // MARK: - Request Handlers

    private func handleGetStatusRequest(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        logger.debug("GetStatus request from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        // Build response with server info
        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: 0,  // No error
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

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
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

            try? await sendDDP(to: destination, payload: response)
            return
        }

        // Allocate session ID
        let sessionID = allocateSessionID()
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

        // Create session
        let session = ASPServerSessionImpl(
            sessionID: sessionID,
            clientAddress: clientAddress,
            server: self
        )
        sessions[sessionID] = session

        // Send OpenSession response: SSS (byte 0), SessionID (byte 1), Error (bytes 2-3)
        let responseUserBytes: UInt32 = UInt32(slsSocket) << 24 | UInt32(sessionID) << 16 | 0

        // Cache the response for retransmission handling
        openSessionCache[cacheKey] = OpenSessionCacheEntry(
            responseUserBytes: responseUserBytes,
            sessionID: sessionID,
            timestamp: Date()
        )

        logger.debug("OpenSession response: SSS=\(slsSocket) sessionID=\(sessionID) userBytes=0x\(responseUserBytes.hex(8)) tid=\(header.transactionID) -> \(destination.network).\(destination.node):\(destination.socket)")

        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: responseUserBytes,
            payload: Data(),
            sequence: 0,
            endOfMessage: true
        )

        let responseHex = response.hex(separator: " ")
        logger.debug("OpenSession ATP response: \(responseHex)")

        do {
            try await sendDDP(to: destination, payload: response)
            logger.info("Session \(sessionID) opened for client \(clientAddress.node):\(clientAddress.socket)")

            // Yield the session
            sessionContinuation.yield(session)
        } catch {
            logger.error("Failed to send OpenSession response: \(error)")
            sessions.removeValue(forKey: sessionID)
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

    private func handleCommand(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let function = UInt8(header.userBytes >> 24)
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)
        let sequence = UInt16(header.userBytes & 0xFFFF)

        logger.debug("ASP command received: func=\(function) session=\(sessionID) seq=\(sequence) tid=\(header.transactionID) bitmap=0x\(header.bitmapOrSeq.hex(2)) from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        guard let session = sessions[sessionID], session.isFromWorkstation(datagram) else {
            logger.warning("Command for unknown session \(sessionID) (or not from its workstation), active sessions: \(Array(sessions.keys))")
            // Send aspSessClosed error (-1077) so client knows to reconnect
            let destination = AppleTalkAddress(
                network: datagram.sourceNet,
                node: datagram.sourceNode,
                socket: datagram.sourceSocket
            )
            let errorResponse = buildATPResponse(
                transactionID: header.transactionID,
                userBytes: UInt32(bitPattern: -1077),  // aspSessClosed
                payload: Data(),
                sequence: 0,
                endOfMessage: true
            )
            try? await sendDDP(to: destination, payload: errorResponse)
            return
        }

        // Determine if this is a Write command (function 6) vs Command (function 2)
        let isWrite = (function == ASPConstants.functionWrite)

        // For Write, the payload may have a 2-byte CBSize prefix
        var commandPayload = header.payload
        if isWrite && commandPayload.count >= 2 {
            // Skip CBSize prefix (2 bytes)
            let cbSize = Int(commandPayload[0]) << 8 | Int(commandPayload[1])
            if cbSize <= commandPayload.count - 2 {
                commandPayload = commandPayload.subdata(in: 2..<(2 + cbSize))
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
            source: source
        )
    }

    private func handleTickle(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)

        logger.trace("Tickle from session \(sessionID)")
        // The workstation tickles the SLS. Answer only for a session that
        // the sender opened (or a tickle before one is known to us).
        if let session = sessions[sessionID], !session.isFromWorkstation(datagram) {
            logger.debug("Tickle for session \(sessionID) not from its workstation: ignored")
            return
        }

        // Echo back the userBytes
        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        let response = buildATPResponse(
            transactionID: header.transactionID,
            userBytes: header.userBytes,
            payload: Data(),
            sequence: 0,
            endOfMessage: true
        )

        try? await sendDDP(to: destination, payload: response)
    }

    private func handleCloseSession(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)

        logger.debug("CloseSession for session \(sessionID)")
        // Only the workstation that opened the session may close it.
        if let session = sessions[sessionID], !session.isFromWorkstation(datagram) {
            logger.warning("CloseSession for session \(sessionID) from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket), not its workstation: ignored")
            return
        }

        // Send response first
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

        // Remove session
        if let session = sessions.removeValue(forKey: sessionID) {
            await session.markClosed()
        }
    }

    // MARK: - WriteContinue Support

    private func handleWriteContinueResponse(header: ATPHeader, from datagram: AppleTalkDatagram) async {
        // Find the session that's waiting for this response
        for (_, session) in sessions where session.isFromWorkstation(datagram) {
            if await session.handleWriteContinueResponse(
                transactionID: header.transactionID,
                sequence: header.bitmapOrSeq,
                endOfMessage: header.control & ATPConstants.endOfMessageBit != 0,
                payload: header.payload
            ) {
                return
            }
        }
    }

    // MARK: - AEP (Echo Protocol) Support

    private func handleEchoPacket(_ datagram: AppleTalkDatagram) async {
        // AEP is simple: echo back the payload to the sender
        // First byte is function: 1 = request, 2 = reply
        guard datagram.payload.count >= 1, datagram.payload[0] == 1 else {
            return  // Only respond to echo requests
        }

        logger.debug("AEP Echo request from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket) (\(datagram.payload.count) bytes)")

        // Build reply: change function byte to 2 (reply), keep rest of payload
        var reply = datagram.payload
        reply[0] = 2  // Echo reply

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        do {
            try await io.sendDDP(
                destination: destination,
                sourceSocket: 4,  // Echo socket
                protocolType: 4,  // AEP
                payload: reply
            )
        } catch {
            logger.error("Failed to send AEP reply: \(error)")
        }
    }

    // MARK: - NBP Support

    private func handleNBPPacket(_ datagram: AppleTalkDatagram) async {
        // Parse as lookup request
        guard let (nbpID, requestTuple) = NBPParser.parseLookupRequest(datagram.payload) else {
            return
        }

        logger.debug("NBP lookup: object='\(requestTuple.object)' type='\(requestTuple.type)' zone='\(requestTuple.zone)' from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        // Check if any of our registered names match
        var matchingTuples: [NBPTuple] = []

        for (regObject, regType, regZone) in registeredNames {
            if nbpMatches(pattern: requestTuple.object, value: regObject) &&
               nbpMatches(pattern: requestTuple.type, value: regType) &&
               nbpMatches(pattern: requestTuple.zone, value: regZone) {
                let tuple = NBPTuple(
                    network: localAddress.network,
                    node: localAddress.node,
                    socket: slsSocket,  // AFP server socket
                    object: regObject,
                    type: regType,
                    zone: regZone
                )
                matchingTuples.append(tuple)
                logger.debug("NBP match found: \(regObject):\(regType)@\(regZone)")
            }
        }

        if !matchingTuples.isEmpty {
            await sendNBPReply(
                to: AppleTalkAddress(
                    network: datagram.sourceNet,
                    node: datagram.sourceNode,
                    socket: datagram.sourceSocket
                ),
                id: nbpID,
                tuples: matchingTuples
            )
        }
    }

    private func nbpMatches(pattern: String, value: String) -> Bool {
        // "=" matches any single name, "*" matches any zone
        if pattern == "=" || pattern == "*" {
            return true
        }
        // Case-insensitive comparison for names
        return pattern.lowercased() == value.lowercased()
    }

    private func sendNBPReply(to destination: AppleTalkAddress, id: UInt8, tuples: [NBPTuple]) async {
        let packet = NBPBuilder.lookupReplyPacket(id: id, tuples: tuples)

        logger.debug("Sending NBP reply to \(destination.network).\(destination.node):\(destination.socket) with \(tuples.count) tuple(s)")

        do {
            try await io.sendDDP(
                destination: destination,
                sourceSocket: NBPConstants.nisSocket,  // Reply from NIS socket (2)
                protocolType: DDPConstants.protocolNBP,
                payload: packet
            )
        } catch {
            logger.error("Failed to send NBP reply: \(error)")
        }
    }

    // MARK: - Session Support Methods (called by ASPServerSessionImpl)

    func sendResponse(
        to destination: AppleTalkAddress,
        transactionID: UInt16,
        errorCode: Int32,
        payload: Data
    ) async throws {
        logger.debug("Sending ASP response: tid=\(transactionID) error=\(errorCode) payloadLen=\(payload.count) to \(destination.network).\(destination.node):\(destination.socket)")
        let userBytes = UInt32(bitPattern: errorCode)

        // Split large payloads across multiple ATP packets (max 578 bytes each)
        let packetCount = max(1, (payload.count + kATPMaxPayloadSize - 1) / kATPMaxPayloadSize)

        if packetCount > kATPMaxPacketsPerTransaction {
            logger.error("Response too large for ATP: \(payload.count) bytes (max is \(kATPMaxTransactionPayload))")
            // Send error response instead
            let errorResponse = buildATPResponse(
                transactionID: transactionID,
                userBytes: UInt32(bitPattern: Int32(-5014)),  // miscErr
                payload: Data(),
                sequence: 0,
                endOfMessage: true
            )
            try await sendDDP(to: destination, payload: errorResponse)
            return
        }

        logger.trace("Sending \(packetCount) ATP packet(s) for \(payload.count) bytes")

        // Build all ATP packets first, then send in a single batch to avoid actor contention
        var atpPackets: [Data] = []
        for seq in 0..<packetCount {
            let start = seq * kATPMaxPayloadSize
            let end = min(start + kATPMaxPayloadSize, payload.count)
            let chunk = payload.subdata(in: start..<end)
            let isLast = (seq == packetCount - 1)

            let response = buildATPResponse(
                transactionID: transactionID,
                userBytes: userBytes,
                payload: chunk,
                sequence: UInt8(seq),
                endOfMessage: isLast
            )
            atpPackets.append(response)
        }

        // Send all packets in a single actor call to avoid contention with readDDP
        try await sendDDPBatch(to: destination, payloads: atpPackets)
        logger.trace("ASP response sent (\(packetCount) packet(s))")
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

        var packet = Data()
        packet.append(ATPConstants.requestControl(exactlyOnce: true))
        packet.append(bitmap ?? Self.packetBitmap(forBytes: bufferSize))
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

    /// CloseSess request (ATP ALO) from the server to a workstation.
    private func sendCloseSession(sessionID: UInt8, to workstation: AppleTalkAddress) async {
        let userBytes = UInt32(ASPConstants.functionClose) << 24 | UInt32(sessionID) << 16
        let transactionID = UInt16.random(in: 1...65535)
        var packet = Data()
        packet.append(ATPConstants.requestControl(exactlyOnce: false))
        packet.append(ATPConstants.bitmapSingle)
        packet.append(UInt8((transactionID >> 8) & 0xFF))
        packet.append(UInt8(transactionID & 0xFF))
        packet.append(UInt8((userBytes >> 24) & 0xFF))
        packet.append(UInt8((userBytes >> 16) & 0xFF))
        packet.append(UInt8((userBytes >> 8) & 0xFF))
        packet.append(UInt8(userBytes & 0xFF))
        do {
            try await sendDDP(to: workstation, payload: packet)
        } catch {
            logger.debug("CloseSess to session \(sessionID) failed: \(error)")
        }
    }

    /// ATP TRel: tells the responder of an exactly-once transaction that
    /// its response arrived, so it can drop it instead of holding it until
    /// its release timer (30 seconds on a classic Mac) runs out.
    func sendRelease(to destination: AppleTalkAddress, transactionID: UInt16) async throws {
        var packet = Data([ATPConstants.releaseControl, 0])
        packet.append(UInt8((transactionID >> 8) & 0xFF))
        packet.append(UInt8(transactionID & 0xFF))
        packet.append(contentsOf: [0, 0, 0, 0])
        try await sendDDP(to: destination, payload: packet)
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

        return 0  // No available IDs
    }

    private func parseATPHeader(_ data: Data) -> ATPHeader? {
        guard data.count >= ATPConstants.headerSize else { return nil }
        let control = data[0]
        let bitmapOrSeq = data[1]
        let tid = UInt16(data[2]) << 8 | UInt16(data[3])
        let userBytes = UInt32(data[4]) << 24 | UInt32(data[5]) << 16 | UInt32(data[6]) << 8 | UInt32(data[7])
        let payload = data.subdata(in: 8..<data.count)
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

    private nonisolated let clientAddress: AppleTalkAddress
    private weak var server: ASPServer?
    private var isClosed = false

    // Pending commands queue
    private var pendingCommands: [PendingCommand] = []
    private var commandContinuation: CheckedContinuation<PendingCommand?, Never>?

    // WriteContinue tracking: the response packets of each WriteContinue
    // transaction, by ATP sequence number, until all are in.
    struct WriteContinueResponse {
        let wanted: UInt8
        var packets: [UInt8: Data] = [:]
        var endOfMessage: UInt8?
        var waiter: CheckedContinuation<Void, Never>?

        /// Sequence numbers 0…last all present, where last is the packet
        /// marked end-of-message, or the last packet asked for.
        var isComplete: Bool {
            let last = endOfMessage ?? UInt8(7 - wanted.leadingZeroBitCount)
            return (0...last).allSatisfy { packets[$0] != nil }
        }

        /// The packets asked for and not yet received.
        var missing: UInt8 {
            var bits: UInt8 = 0
            for seq in 0..<UInt8(8) where wanted & (1 << seq) != 0 && packets[seq] == nil {
                if let end = endOfMessage, seq > end { continue }
                bits |= 1 << seq
            }
            return bits
        }

        var data: Data {
            let last = endOfMessage ?? UInt8(7 - wanted.leadingZeroBitCount)
            return (0...last).reduce(into: Data()) { $0.append(packets[$1] ?? Data()) }
        }
    }
    private var writeContinues: [UInt16: WriteContinueResponse] = [:]
    /// How long one WriteContinue request waits before it is sent again, and
    /// how many times it is sent.
    private static let writeContinueRetryNanoseconds: UInt64 = 2_000_000_000
    private static let writeContinueAttempts = 8

    struct PendingCommand {
        let transactionID: UInt16
        let sequence: UInt16
        let payload: Data
        let isWrite: Bool
        let source: AppleTalkAddress
    }

    init(sessionID: UInt8, clientAddress: AppleTalkAddress, server: ASPServer) {
        self.sessionID = sessionID
        self.clientAddress = clientAddress
        self.server = server
    }

    public func receiveCommand() async throws -> AFPIncomingCommand {
        while !isClosed {
            // Check for pending command
            if !pendingCommands.isEmpty {
                let cmd = pendingCommands.removeFirst()
                return await processCommand(cmd)
            }

            // Wait for next command
            let command = await withCheckedContinuation { (continuation: CheckedContinuation<PendingCommand?, Never>) in
                self.commandContinuation = continuation
            }

            guard let cmd = command else {
                throw ASPServerError.sessionClosed
            }

            return await processCommand(cmd)
        }

        throw ASPServerError.sessionClosed
    }

    private func processCommand(_ cmd: PendingCommand) async -> AFPIncomingCommand {
        // Extract AFP command code (first byte of payload)
        let commandCode = cmd.payload.isEmpty ? 0 : cmd.payload[0]
        let afpPayload = cmd.payload

        var writeData: Data? = nil

        // If this is an FPWrite command (0x21), we need to handle WriteContinue
        if cmd.isWrite || commandCode == 0x21 {
            // FPWrite payload structure:
            // [0]: Command code (0x21)
            // [1]: Flag
            // [2-3]: ForkRefNum
            // [4-7]: Offset
            // [8-11]: ReqCount (number of bytes to write)

            if afpPayload.count >= 12 {
                let reqCount = Int(afpPayload[8]) << 24 | Int(afpPayload[9]) << 16 |
                               Int(afpPayload[10]) << 8 | Int(afpPayload[11])

                if reqCount > 0 {
                    // Collect write data via WriteContinue
                    writeData = await collectWriteData(
                        source: cmd.source,
                        sequence: cmd.sequence,
                        totalSize: reqCount
                    )
                }
            }
        }

        // Store transaction info for response
        currentTransaction = (cmd.transactionID, cmd.source)

        return AFPIncomingCommand(
            commandCode: commandCode,
            payload: afpPayload,
            writeData: writeData
        )
    }

    // Store current transaction for sendResponse
    private var currentTransaction: (transactionID: UInt16, source: AppleTalkAddress)?

    public func sendResponse(_ response: AFPServerResponse) async throws {
        guard let server = server, let transaction = currentTransaction else {
            throw ASPServerError.noTransaction
        }

        try await server.sendResponse(
            to: transaction.source,
            transactionID: transaction.transactionID,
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
        return await collectWriteData(source: transaction.source, sequence: 0, totalSize: bufferSize)
    }

    public func sendAttention(_ flags: UInt16) async throws {
        // Attention mechanism for server notifications
        // Not implemented in basic version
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
        source: AppleTalkAddress
    ) {
        let cmd = PendingCommand(
            transactionID: transactionID,
            sequence: sequence,
            payload: payload,
            isWrite: isWrite,
            source: source
        )

        if let continuation = commandContinuation {
            commandContinuation = nil
            continuation.resume(returning: cmd)
        } else {
            pendingCommands.append(cmd)
        }
    }

    func handleWriteContinueResponse(transactionID: UInt16, sequence: UInt8, endOfMessage: Bool, payload: Data) -> Bool {
        guard var response = writeContinues[transactionID] else { return false }
        guard sequence < 8 else { return true }
        response.packets[sequence] = payload
        if endOfMessage { response.endOfMessage = sequence }
        if response.isComplete, let waiter = response.waiter {
            response.waiter = nil
            writeContinues[transactionID] = response
            waiter.resume()
        } else {
            writeContinues[transactionID] = response
        }
        return true
    }

    /// Waits until the transaction's response is complete or `nanoseconds`
    /// pass; true when complete.
    private func waitForWriteContinue(_ tid: UInt16, nanoseconds: UInt64) async -> Bool {
        if writeContinues[tid]?.isComplete ?? true { return true }
        let timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            await self?.wakeWriteContinue(tid)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writeContinues[tid]?.waiter = continuation
        }
        timeout.cancel()
        return writeContinues[tid]?.isComplete ?? false
    }

    private func wakeWriteContinue(_ tid: UInt16) {
        if let waiter = writeContinues[tid]?.waiter {
            writeContinues[tid]?.waiter = nil
            waiter.resume()
        }
    }

    func markClosed() {
        isClosed = true
        commandContinuation?.resume(returning: nil)
        commandContinuation = nil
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
        for attempt in 0..<Self.writeContinueAttempts {
            let missing = writeContinues[tid]?.missing ?? 0
            do {
                _ = try await server.sendWriteContinue(
                    to: source,
                    sessionID: sessionID,
                    sequence: sequence,
                    bufferSize: size,
                    transactionID: tid,
                    bitmap: attempt == 0 || missing == 0 ? wanted : missing
                )
            } catch {
                logger.error("WriteContinue failed: \(error)")
                break
            }
            if await waitForWriteContinue(tid, nanoseconds: Self.writeContinueRetryNanoseconds) {
                complete = true
                break
            }
        }
        guard complete, let response = writeContinues[tid] else {
            logger.error("WriteContinue tid=\(tid): no complete response")
            return Data()
        }
        try? await server.sendRelease(to: source, transactionID: tid)
        return response.data.prefix(totalSize)
    }
}
