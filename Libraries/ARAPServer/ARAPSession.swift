// ARAPSession.swift
// ARAPServer
//
// Pure-Swift, WASI-safe ARAP 1.0/2.0 server session actor handling the full
// dial-in lifecycle over any `SerialByteStream`:
//   AT Modem Negotiation -> MNP4 Link Setup (LR/LT/LA/LD) ->
//   ARAP Version Negotiation (0x010001 / 0x010002) ->
//   DES Challenge-Response / Guest Authentication ->
//   Virtual AppleTalk Node Assignment (START_INFO + ZONE_LIST) ->
//   Bidirectional DDP Tunneling into `ARAPRouterPort` / `AppleTalkRouter`.
//
// Authoritative Specifications:
// - ITU-T Recommendation V.42 Annex A (MNP4 async framing & reliable link).
// - Apple Computer, "Apple Remote Access Protocol (ARAP) Version 2.0 External
//   Reference Specification" (R0612LL/B, September 1994), §§2–5.
// - Apple Computer, "Inside AppleTalk, Second Edition" (1990), Ch. 4 (DDP).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
import AppleTalkCore

private let sessionLogger = Logger(label: "com.codebutler.aftertalk.arap.session")

// MARK: - User Account, Auth Policy & Configuration

/// A registered dial-in user credential for ARAP 2.0 DES challenge-response authentication
/// per Apple ARAP 2.0 ERS §4.2 & IETF RFC 2869 §5.1.
public struct ARAPUserAccount: Equatable, Hashable, Codable, Sendable {
    /// MacRoman username (matched case-insensitively per Classic Mac Users & Groups conventions).
    public var username: String
    /// Plaintext password (up to 8 MacRoman characters used as the 64-bit DES key).
    public var password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

/// Authentication policy enforced by an `ARAPSession` during the `AUTH_CHALLENGE` /
/// `AUTH_RESPONSE` exchange (Apple ARAP 2.0 ERS §4.2).
public struct ARAPAuthPolicy: Equatable, Codable, Sendable {
    /// Allow unauthenticated Guest dial-in sessions.
    public var allowGuest: Bool
    /// Registered user accounts verified via 64-bit DES mutual challenge-response.
    public var users: [ARAPUserAccount]

    public init(allowGuest: Bool = true, users: [ARAPUserAccount] = []) {
        self.allowGuest = allowGuest
        self.users = users
    }

    /// Advertised `ARAPAuthMethod` sent to the dial-in Mac in `AUTH_CHALLENGE`.
    public var advertisedMethod: ARAPAuthMethod {
        if allowGuest && !users.isEmpty {
            return .guestOrRegisteredUser
        } else if allowGuest {
            return .guestOnly
        } else {
            return .desChallengeResponse
        }
    }

    /// Look up a configured user account case-insensitively (matching AppleTalk Table D-2 / Users & Groups).
    public func account(forUsername username: String) -> ARAPUserAccount? {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return users.first { AppleTalkNameCodec.equalsCaseInsensitive($0.username, trimmed) }
    }
}

/// Session-level configuration passed to each `ARAPSession`.
public struct ARAPSessionConfiguration: Equatable, Sendable {
    /// Server name advertised in `AUTH_CHALLENGE`.
    public var serverName: String
    /// Optional login greeting banner sent in `AUTH_CHALLENGE`.
    public var banner: String
    /// Authentication policy (guest and/or registered DES accounts).
    public var authPolicy: ARAPAuthPolicy
    /// AT modem state machine mode (`nullModemEmulator`, `physicalModemAnswer`, or `directRawMNP4`).
    public var modemMode: ATModemMode
    /// Advertised baud rate for emulated `CONNECT <baud>` responses.
    public var baudRate: UInt32
    /// Custom AT init command when `modemMode == .physicalModemAnswer`.
    public var physicalModemInit: String
    /// Maximum allowed connection duration in seconds (`0` = unlimited).
    public var maxConnectTimeSeconds: UInt32
    /// Link parameters proposed in MNP4 `LR` reply.
    public var mnpParameters: MNP4LinkParameters

    public init(
        serverName: String = ARAPConstants.defaultServerName,
        banner: String = "",
        authPolicy: ARAPAuthPolicy = ARAPAuthPolicy(allowGuest: true, users: []),
        modemMode: ATModemMode = .nullModemEmulator,
        baudRate: UInt32 = ARAPConstants.defaultBaudRate,
        physicalModemInit: String = "ATZ\r",
        maxConnectTimeSeconds: UInt32 = 0,
        mnpParameters: MNP4LinkParameters = .arapDefault
    ) {
        self.serverName = serverName
        self.banner = banner
        self.authPolicy = authPolicy
        self.modemMode = modemMode
        self.baudRate = baudRate
        self.physicalModemInit = physicalModemInit
        self.maxConnectTimeSeconds = maxConnectTimeSeconds
        self.mnpParameters = mnpParameters
    }
}

// MARK: - Live Client Snapshot

/// Lifecycle phase of a single ARAP dial-in session.
public enum ARAPSessionPhase: String, Codable, Equatable, Sendable {
    case awaitingCarrier = "Awaiting Carrier"
    case mnpNegotiation = "MNP4 Handshake"
    case versionNegotiation = "ARAP Version"
    case authenticating = "Authenticating"
    case configuring = "Configuring"
    case active = "Connected"
    case disconnected = "Disconnected"
}

/// Immutable snapshot of an active or recently connected ARAP dial-in client for CLI & Platinum GUI.
public struct ARAPClientSnapshot: Identifiable, Equatable, Sendable {
    public let id: String
    public let transportDescription: String
    public let phase: ARAPSessionPhase
    public let username: String
    public let isGuest: Bool
    public let arapVersion: ARAPVersion?
    public let assignedAddress: AppleTalkAddress?
    public let connectSpeed: UInt32?
    public let connectedAt: Date
    public let rxPackets: UInt64
    public let txPackets: UInt64
    public let rxBytes: UInt64
    public let txBytes: UInt64

    /// Formatted AppleTalk address (`"500.2"`) or `"—"` prior to node assignment.
    public var addressDisplay: String {
        guard let addr = assignedAddress else { return "—" }
        return "\(addr.network).\(addr.node)"
    }

    /// Display user label (`"Guest"` or registered username).
    public var userDisplay: String {
        if isGuest { return "Guest" }
        return username.isEmpty ? "Negotiating..." : username
    }

    public init(
        id: String,
        transportDescription: String,
        phase: ARAPSessionPhase,
        username: String,
        isGuest: Bool,
        arapVersion: ARAPVersion?,
        assignedAddress: AppleTalkAddress?,
        connectSpeed: UInt32?,
        connectedAt: Date,
        rxPackets: UInt64,
        txPackets: UInt64,
        rxBytes: UInt64,
        txBytes: UInt64
    ) {
        self.id = id
        self.transportDescription = transportDescription
        self.phase = phase
        self.username = username
        self.isGuest = isGuest
        self.arapVersion = arapVersion
        self.assignedAddress = assignedAddress
        self.connectSpeed = connectSpeed
        self.connectedAt = connectedAt
        self.rxPackets = rxPackets
        self.txPackets = txPackets
        self.rxBytes = rxBytes
        self.txBytes = txBytes
    }
}

/// Callback delegate bridging an `ARAPSession` to an `ARAPRouterPort` (or custom test sink).
public protocol ARAPSessionRouterBridge: AnyObject, Sendable {
    /// Allocate a virtual AppleTalk node for this session after authentication succeeds.
    func registerSession(
        sessionID: String,
        preferredNode: UInt8,
        deliverOutbound: @escaping @Sendable (DDPDatagram) async -> Void
    ) async -> ARAPNodeAssignment?

    /// Release the virtual AppleTalk node when the session terminates.
    func unregisterSession(sessionID: String) async

    /// Forward an inbound AppleTalk DDP datagram from the dial-in Mac into the AppleTalk router.
    func forwardInboundDDP(_ datagram: DDPDatagram, fromSessionID sessionID: String) async
}

/// Virtual AppleTalk node assignment returned by `ARAPSessionRouterBridge.registerSession`.
public struct ARAPNodeAssignment: Equatable, Sendable {
    public let clientAddress: AppleTalkAddress
    public let serverAddress: AppleTalkAddress
    public let netRangeStart: UInt16
    public let netRangeEnd: UInt16
    public let defaultZone: String
    public let allZones: [String]

    public init(
        clientAddress: AppleTalkAddress,
        serverAddress: AppleTalkAddress,
        netRangeStart: UInt16,
        netRangeEnd: UInt16,
        defaultZone: String,
        allZones: [String]
    ) {
        self.clientAddress = clientAddress
        self.serverAddress = serverAddress
        self.netRangeStart = netRangeStart
        self.netRangeEnd = netRangeEnd
        self.defaultZone = defaultZone
        self.allZones = allZones
    }
}

// MARK: - ARAP Session Actor

/// Actor managing a single dial-in ARAP 1.0/2.0 client session over a `SerialByteStream`.
public actor ARAPSession {
    public nonisolated let id: String
    public let configuration: ARAPSessionConfiguration

    private let stream: any SerialByteStream
    private weak var routerBridge: (any ARAPSessionRouterBridge)?
    private let onUpdate: (@Sendable (ARAPClientSnapshot) -> Void)?
    private let onEnded: (@Sendable (String) -> Void)?

    private var modem: ATModemResponder
    private var framer = MNP4AsyncFramer()
    private var mnpLink: MNP4LinkStateMachine
    private var arapReassembler = ARAPStreamReassembler()

    private var phase: ARAPSessionPhase
    private var username: String = ""
    private var isGuest: Bool = false
    private var negotiatedVersion: ARAPVersion?
    private var serverChallenge: Data?
    private var assignment: ARAPNodeAssignment?
    private var connectSpeed: UInt32?
    private let connectedAt = Date()

    private var rxPackets: UInt64 = 0
    private var txPackets: UInt64 = 0
    private var rxBytes: UInt64 = 0
    private var txBytes: UInt64 = 0

    private var runTask: Task<Void, Never>?
    private var isStopped = false

    public init(
        id: String = UUID().uuidString,
        stream: any SerialByteStream,
        configuration: ARAPSessionConfiguration = ARAPSessionConfiguration(),
        routerBridge: (any ARAPSessionRouterBridge)? = nil,
        onUpdate: (@Sendable (ARAPClientSnapshot) -> Void)? = nil,
        onEnded: (@Sendable (String) -> Void)? = nil
    ) {
        self.id = id
        self.stream = stream
        self.configuration = configuration
        self.routerBridge = routerBridge
        self.onUpdate = onUpdate
        self.onEnded = onEnded
        self.modem = ATModemResponder(
            mode: configuration.modemMode,
            advertisedBaudRate: configuration.baudRate,
            physicalInitCommand: configuration.physicalModemInit
        )
        self.mnpLink = MNP4LinkStateMachine(localParameters: configuration.mnpParameters)
        self.phase = (configuration.modemMode == .directRawMNP4) ? .mnpNegotiation : .awaitingCarrier
    }

    /// Current immutable snapshot of this session's state and traffic counters.
    public func snapshot() -> ARAPClientSnapshot {
        ARAPClientSnapshot(
            id: id,
            transportDescription: stream.deviceDescription,
            phase: phase,
            username: username,
            isGuest: isGuest,
            arapVersion: negotiatedVersion,
            assignedAddress: assignment?.clientAddress,
            connectSpeed: connectSpeed,
            connectedAt: connectedAt,
            rxPackets: rxPackets,
            txPackets: txPackets,
            rxBytes: rxBytes,
            txBytes: txBytes
        )
    }

    /// Start processing the underlying serial/TCP byte stream until disconnect or cancellation.
    public func start() async throws {
        guard runTask == nil, !isStopped else { return }
        try await stream.open()

        // Send physical modem init command if configured for real-modem answer mode.
        let initBytes = modem.initialOutboundBytes()
        if !initBytes.isEmpty {
            try await sendRawBytes(initBytes)
        }

        notifyUpdate()
        let incoming = await stream.incomingBytes()
        runTask = Task { [weak self] in
            for await chunk in incoming {
                guard !Task.isCancelled, let self else { break }
                await self.handleIncomingChunk(chunk)
                if await self.phase == .disconnected {
                    break
                }
            }
            await self?.finishSession(sendDisconnect: false)
        }
    }

    /// Wait until this session finishes (useful for single-line serial re-arming and tests).
    public func waitForCompletion() async {
        await runTask?.value
    }

    /// Gracefully disconnect the client by sending ARAP `DISCONNECT` + MNP4 `LD`, releasing
    /// the virtual AppleTalk node, and closing the underlying byte stream.
    public func stop(reason: ARAPResultCode = .serverDisconnect, message: String = "Server shutting down") async {
        guard !isStopped else { return }
        if phase == .active || phase == .configuring || phase == .authenticating || phase == .versionNegotiation {
            let disc = ARAPInternalMessage.disconnect(
                ARAPDisconnectMessage(reasonCode: reason.rawValue, message: message)
            ).encodePacket()
            await sendARAPPacket(disc)
        }
        await finishSession(sendDisconnect: true)
    }

    /// Transmit an outbound AppleTalk `DDPDatagram` from `AppleTalkRouter` to this dial-in Mac.
    public func sendOutboundDDP(_ datagram: DDPDatagram) async {
        guard phase == .active, !isStopped else { return }
        let packet = ARAPDataPacket.encode(datagram: datagram)
        txPackets &+= 1
        await sendARAPPacket(packet)
        notifyUpdate()
    }

    // MARK: - Inbound Byte Processing

    private func handleIncomingChunk(_ chunk: Data) async {
        guard !isStopped, !chunk.isEmpty else { return }
        rxBytes &+= UInt64(chunk.count)

        if modem.state != .onlineData {
            let modemStep = modem.feed(chunk)
            if !modemStep.bytesToSend.isEmpty {
                try? await sendRawBytes(modemStep.bytesToSend)
            }
            if modemStep.enteredDataMode {
                connectSpeed = modemStep.connectSpeed
                phase = .mnpNegotiation
                sessionLogger.info("ARAP session \(id) carrier up (\(connectSpeed ?? configuration.baudRate) bps)")
                notifyUpdate()
            }
            if !modemStep.trailingDataBytes.isEmpty {
                await feedMNP4Bytes(modemStep.trailingDataBytes)
            }
            return
        }

        await feedMNP4Bytes(chunk)
    }

    private func feedMNP4Bytes(_ bytes: Data) async {
        let events = framer.feed(bytes)
        for event in events {
            switch event {
            case .error(let err):
                sessionLogger.debug("ARAP session \(id) MNP4 framing error: \(err)")
            case .frame(let rawLPDU):
                await handleMNP4Frame(rawLPDU)
            }
        }
    }

    private func handleMNP4Frame(_ rawLPDU: Data) async {
        let lpdu: MNP4LPDU
        do {
            lpdu = try MNP4LPDU.decode(rawLPDU)
        } catch {
            sessionLogger.debug("ARAP session \(id) invalid MNP4 LPDU: \(error)")
            return
        }

        let step = mnpLink.handleIncoming(lpdu)
        for frame in step.framesToSend {
            try? await sendRawBytes(frame)
        }

        if step.linkEstablished {
            // MNP4 link established -> begin ARAP handshake by advertising server versions
            // (Apple ARAP 2.0 ERS §4.1: SRVRVERSION).
            phase = .versionNegotiation
            sessionLogger.info("ARAP session \(id) MNP4 established (k=\(mnpLink.negotiatedParameters.windowSize), N401=\(mnpLink.negotiatedParameters.maxInfoLength))")
            let srvrVersion = ARAPInternalMessage.serverVersion(
                ARAPServerVersionMessage(lowestVersion: .v1_0, highestVersion: .v2_0, capabilities: 0)
            ).encodePacket()
            await sendARAPPacket(srvrVersion)
            notifyUpdate()
        }

        for userChunk in step.deliveredData {
            do {
                let packets = try arapReassembler.feed(userChunk)
                for packet in packets {
                    await handleARAPPacket(packet)
                }
            } catch {
                sessionLogger.warning("ARAP session \(id) stream reassembly error: \(error)")
                await finishSession(sendDisconnect: true)
                return
            }
        }

        if let reason = step.disconnectedReason {
            sessionLogger.info("ARAP session \(id) received MNP4 LD (reason 0x\(String(reason, radix: 16)))")
            await finishSession(sendDisconnect: false)
        }
    }

    // MARK: - ARAP Control & Data Packet State Machine (ARAP 2.0 ERS §§4–5)

    private func handleARAPPacket(_ packet: ARAPPacket) async {
        guard !isStopped else { return }

        if packet.isInternal {
            do {
                let message = try ARAPInternalMessage.decode(from: packet)
                await handleInternalMessage(message)
            } catch {
                sessionLogger.warning("ARAP session \(id) failed to decode internal packet: \(error)")
            }
            return
        }

        // AppleTalk Data Packet (flags = 0x10, ARAP 2.0 ERS §5)
        guard phase == .active, let assignment else {
            sessionLogger.debug("ARAP session \(id) ignoring data packet before active phase")
            return
        }

        do {
            var datagram = try ARAPDataPacket.decode(
                from: packet,
                defaultSourceNet: assignment.clientAddress.network,
                defaultDestNet: assignment.serverAddress.network
            )
            // Ensure dial-in client's DDP source address matches its assigned virtual node if omitted.
            if datagram.source.network == 0 && datagram.source.node == 0 {
                datagram = DDPDatagram(
                    source: AppleTalkAddress(
                        network: assignment.clientAddress.network,
                        node: assignment.clientAddress.node,
                        socket: datagram.source.socket
                    ),
                    destination: datagram.destination,
                    protocolType: datagram.protocolType,
                    payload: datagram.payload,
                    hopCount: datagram.hopCount,
                    checksum: datagram.checksum,
                    isShortHeader: false
                )
            }
            rxPackets &+= 1
            notifyUpdate()
            await routerBridge?.forwardInboundDDP(datagram, fromSessionID: id)
        } catch {
            sessionLogger.debug("ARAP session \(id) malformed ARAP data packet: \(error)")
        }
    }

    private func handleInternalMessage(_ message: ARAPInternalMessage) async {
        switch message {
        case .clientVersion(let msg):
            guard phase == .versionNegotiation else { return }
            negotiatedVersion = msg.chosenVersion
            phase = .authenticating

            // Generate 8-byte DES challenge nonce and transmit AUTH_CHALLENGE (ARAP 2.0 ERS §4.2).
            let challenge = ARAPAuthCrypto.generateChallenge()
            serverChallenge = challenge
            let authChallenge = ARAPInternalMessage.authChallenge(
                ARAPAuthChallengeMessage(
                    authMethod: configuration.authPolicy.advertisedMethod,
                    serverChallenge: challenge,
                    serverName: configuration.serverName,
                    banner: configuration.banner
                )
            ).encodePacket()
            await sendARAPPacket(authChallenge)
            notifyUpdate()

        case .authResponse(let msg):
            guard phase == .authenticating, let challenge = serverChallenge else { return }
            await processAuthResponse(msg, serverChallenge: challenge)

        case .remoteConfig(let msg):
            guard phase == .configuring else { return }
            await completeConfiguration(preferredNode: msg.preferredNode)

        case .tickle(let msg):
            // Echo tickle back to keep idle dial-in sessions alive (ARAP 2.0 ERS §4.5).
            let reply = ARAPInternalMessage.tickle(
                ARAPTickleMessage(sequence: msg.sequence, idleSeconds: 0)
            ).encodePacket()
            await sendARAPPacket(reply)

        case .disconnect(let msg):
            sessionLogger.info("ARAP session \(id) client requested disconnect (code \(msg.reasonCode): \(msg.message))")
            await finishSession(sendDisconnect: true)

        case .serverVersion, .authChallenge, .authResult, .startInfo, .zoneList:
            // Server-to-client messages; ignore if echoed by misbehaving peer.
            break
        }
    }

    /// Authenticate a client `AUTH_RESPONSE` (Guest or DES mutual challenge-response)
    /// per Apple ARAP 2.0 ERS §4.2 & RFC 2869 §5.1.
    private func processAuthResponse(_ msg: ARAPAuthResponseMessage, serverChallenge: Data) async {
        if msg.isGuest {
            guard configuration.authPolicy.allowGuest else {
                let fail = ARAPInternalMessage.authResult(
                    ARAPAuthResultMessage(
                        resultCode: .guestNotAllowed,
                        message: "Guest access is disabled on this ARAP server."
                    )
                ).encodePacket()
                await sendARAPPacket(fail)
                await finishSession(sendDisconnect: true)
                return
            }

            isGuest = true
            username = "Guest"
            let ok = ARAPInternalMessage.authResult(
                ARAPAuthResultMessage(resultCode: .ok, message: "Welcome, Guest.")
            ).encodePacket()
            await sendARAPPacket(ok)
            await transitionPostAuth()
            return
        }

        // Registered user DES challenge-response authentication.
        guard let account = configuration.authPolicy.account(forUsername: msg.username) else {
            let fail = ARAPInternalMessage.authResult(
                ARAPAuthResultMessage(
                    resultCode: .userNotFound,
                    message: "Unknown user '\(msg.username)'."
                )
            ).encodePacket()
            await sendARAPPacket(fail)
            await finishSession(sendDisconnect: true)
            return
        }

        do {
            let valid = try ARAPAuthCrypto.verifyResponse(
                msg.clientResponse,
                forChallenge: serverChallenge,
                password: account.password
            )
            guard valid else {
                let fail = ARAPInternalMessage.authResult(
                    ARAPAuthResultMessage(
                        resultCode: .invalidCredentials,
                        message: "Incorrect password."
                    )
                ).encodePacket()
                await sendARAPPacket(fail)
                await finishSession(sendDisconnect: true)
                return
            }

            // Mutual authentication: encrypt clientChallenge with the same user password DES key.
            let serverResponse = try ARAPAuthCrypto.computeResponse(
                challenge: msg.clientChallenge,
                password: account.password
            )
            isGuest = false
            username = account.username

            let ok = ARAPInternalMessage.authResult(
                ARAPAuthResultMessage(
                    resultCode: .ok,
                    serverResponse: serverResponse,
                    message: "Authenticated as \(account.username)."
                )
            ).encodePacket()
            await sendARAPPacket(ok)
            await transitionPostAuth()
        } catch {
            let fail = ARAPInternalMessage.authResult(
                ARAPAuthResultMessage(
                    resultCode: .invalidCredentials,
                    message: "Authentication error."
                )
            ).encodePacket()
            await sendARAPPacket(fail)
            await finishSession(sendDisconnect: true)
        }
    }

    /// Advance after successful auth: ARAP 2.0 waits for `REMOTE_CONFIG`; ARAP 1.0 assigns
    /// node & sends `START_INFO` + `ZONE_LIST` immediately (ARAP 2.0 ERS §4.3).
    private func transitionPostAuth() async {
        phase = .configuring
        notifyUpdate()
        if negotiatedVersion == .v1_0 {
            await completeConfiguration(preferredNode: 0)
        }
    }

    /// Register the virtual AppleTalk node with `ARAPRouterPort` and send `START_INFO` + `ZONE_LIST`.
    private func completeConfiguration(preferredNode: UInt8) async {
        let nodeAssignment: ARAPNodeAssignment
        if let bridge = routerBridge {
            guard let allocated = await bridge.registerSession(
                sessionID: id,
                preferredNode: preferredNode,
                deliverOutbound: { [weak self] datagram in
                    await self?.sendOutboundDDP(datagram)
                }
            ) else {
                let disc = ARAPInternalMessage.disconnect(
                    ARAPDisconnectMessage(
                        reasonCode: ARAPResultCode.noNodeAvailable.rawValue,
                        message: "No free AppleTalk node addresses available."
                    )
                ).encodePacket()
                await sendARAPPacket(disc)
                await finishSession(sendDisconnect: true)
                return
            }
            nodeAssignment = allocated
        } else {
            // Standalone fallback (used when testing ARAPSession without a router bridge).
            let node = (preferredNode >= 2 && preferredNode <= 254) ? preferredNode : 2
            nodeAssignment = ARAPNodeAssignment(
                clientAddress: AppleTalkAddress(network: ARAPConstants.defaultNetwork, node: node, socket: 0),
                serverAddress: AppleTalkAddress(network: ARAPConstants.defaultNetwork, node: 1, socket: 0),
                netRangeStart: ARAPConstants.defaultNetwork,
                netRangeEnd: ARAPConstants.defaultNetwork,
                defaultZone: ARAPConstants.defaultZone,
                allZones: [ARAPConstants.defaultZone]
            )
        }

        assignment = nodeAssignment
        phase = .active

        // Transmit STARTINFOFROMSERVER (ARAP 2.0 ERS §4.3)
        let startInfo = ARAPInternalMessage.startInfo(
            ARAPStartInfoMessage(
                assignedNetwork: nodeAssignment.clientAddress.network,
                assignedNode: nodeAssignment.clientAddress.node,
                serverNetwork: nodeAssignment.serverAddress.network,
                serverNode: nodeAssignment.serverAddress.node,
                netRangeStart: nodeAssignment.netRangeStart,
                netRangeEnd: nodeAssignment.netRangeEnd,
                defaultZone: nodeAssignment.defaultZone,
                maxConnectTimeSeconds: configuration.maxConnectTimeSeconds,
                flags: 0x0001
            )
        ).encodePacket()
        await sendARAPPacket(startInfo)

        // Transmit ZONELISTINFO (ARAP 2.0 ERS §4.4) chunked into <= 16 zones per packet.
        let zones = nodeAssignment.allZones.isEmpty ? [nodeAssignment.defaultZone] : nodeAssignment.allZones
        let chunkSize = 16
        var offset = 0
        while offset < zones.count {
            let end = min(offset + chunkSize, zones.count)
            let chunk = Array(zones[offset..<end])
            let isLast = (end >= zones.count)
            let zl = ARAPInternalMessage.zoneList(ARAPZoneListMessage(isLast: isLast, zones: chunk)).encodePacket()
            await sendARAPPacket(zl)
            offset = end
        }

        sessionLogger.info("ARAP session \(id) active as \(userDisplayForLog) at \(nodeAssignment.clientAddress.network).\(nodeAssignment.clientAddress.node) (zone '\(nodeAssignment.defaultZone)')")
        notifyUpdate()
    }

    private var userDisplayForLog: String {
        isGuest ? "Guest" : username
    }

    // MARK: - Outbound Helpers & Cleanup

    private func sendARAPPacket(_ packet: ARAPPacket) async {
        let framedARAP = packet.encodeFramed()
        let mnpFrames = mnpLink.enqueueUserData(framedARAP)
        for frame in mnpFrames {
            try? await sendRawBytes(frame)
        }
    }

    private func sendRawBytes(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        txBytes &+= UInt64(data.count)
        try await stream.write(data)
    }

    private func finishSession(sendDisconnect: Bool) async {
        guard !isStopped else { return }
        isStopped = true
        if sendDisconnect && mnpLink.state == .established {
            let ld = mnpLink.disconnect(reason: .userInitiated)
            try? await sendRawBytes(ld)
        }
        phase = .disconnected
        await routerBridge?.unregisterSession(sessionID: id)
        await stream.close()
        runTask?.cancel()
        runTask = nil
        notifyUpdate()
        onEnded?(id)
    }

    private func notifyUpdate() {
        onUpdate?(snapshot())
    }
}
