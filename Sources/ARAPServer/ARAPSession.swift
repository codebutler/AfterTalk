// ARAPSession.swift
// ARAPServer
//
// Pure-Swift, WASI-safe authentic ARAP 1.0/2.0 server session actor handling
// the complete Classic Mac OS Apple Remote Access dial-in lifecycle over any
// `SerialByteStream`:
//   AT Modem Negotiation -> Apple AR2 / MNP4 3-Way Link Setup (LR/LR/LA) ->
//   22-Byte Startup Greeting (0x0001/0x0002, "\x0dRemote Access") ->
//   Reliable Stop-and-Wait Internal Handshake (0x0001 SRVRVERSION ->
//   0x0002 REMOTEVERS -> 0x0003 AUTH_CHALLENGE -> 0x0004 AUTH_REQUEST ->
//   0x0005 AUTH_RESULT -> 0x000D SERVER_FEATURE_INFO ->
//   0x0006 STARTINFOFROMSERVER -> 0x0007 STARTINFOFROMREMOTE ->
//   0x0008 ZONELISTINFO -> 0x0009 TICKLE) ->
//   Bidirectional AppleTalk DDP Tunneling (`[0x50, 0x00, 0x00, 0x02]` + Long DDP)
//   into `ARAPRouterPort` / `AppleTalkRouter`, with teardown via AR2 `LD`.
//
// Authoritative Specifications & Verified Binary Citations:
// - Apple Open Transport Remote Access 3.1.3 (`OTLib_AR2.pef` & `OTLib_ARAP.pef`):
//   - Startup greeting: `FUN_100051f4`, `FUN_10005c4c`
//   - Reliable internal queue, `seqNum`, `0x0000` ACK, 2s retransmit:
//     `FUN_10006c4c`, `FUN_10006c80`, `FUN_10006f4c`, `FUN_10007120`, `FUN_10007318`
//   - Server FSM states `0x00..0x17`: `FUN_1000af38`, `FUN_1000befc`, `FUN_1000bff8`,
//     `FUN_10008ec8`, `FUN_1000c694`, `FUN_1000c7bc`, `FUN_10007354`, `FUN_1000cc48`
//   - Teardown via AR2 `LD`: `FUN_10004b14`

public import Foundation
import Logging
public import AppleTalkCore
public import MacIPGateway
public import Utilities

private let sessionLogger = Logger(label: "com.codebutler.aftertalk.arap.session")

// MARK: - User Account, Auth Policy & Configuration

/// A registered dial-in user credential for ARAP 1.0/2.0 DES challenge-response authentication
/// (`OTLib_ARAP.pef` `FUN_10008ec8`, `FUN_1000d4dc(..., 2)`).
public struct ARAPUserAccount: Equatable, Hashable, Codable, Sendable {
    /// MacRoman username (matched case-insensitively per Classic Mac Users & Groups conventions).
    public var username: String
    /// Plaintext password (up to 8 MacRoman characters, left-shifted 1 bit per byte for DES).
    public var password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

/// Authentication policy enforced by an `ARAPSession` during the `AUTH_CHALLENGE` (`0x0003`) /
/// `AUTH_REQUEST` (`0x0004`) / `AUTH_RESULT` (`0x0005`) exchange (`OTLib_ARAP.pef` `FUN_10008c10`).
public struct ARAPAuthPolicy: Equatable, Codable, Sendable {
    /// Allow unauthenticated Guest dial-in sessions (`serverAccessFlags` bit 0 = 1).
    public var allowGuest: Bool
    /// Registered user accounts verified via 64-bit DES (`byte << 1`) mutual challenge-response.
    public var users: [ARAPUserAccount]

    /// Create a policy.
    ///
    /// - Parameter allowGuest: Guest access, or `nil` to allow it only when `users` is empty.
    public init(allowGuest: Bool? = nil, users: [ARAPUserAccount] = []) {
        self.allowGuest = allowGuest ?? users.isEmpty
        self.users = users
    }

    /// `serverAccessFlags` bitmask transmitted in `AUTH_CHALLENGE` (`0x0003` `+16..+19`,
    /// `OTLib_ARAP.pef` `FUN_10009e7c`, `FUN_10008c10`).
    public var serverAccessFlags: ARAPServerAccessFlags {
        allowGuest ? .guestAllowed : []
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
    /// Server name advertised in `STARTINFOFROMSERVER` (`0x0006` `+58..+91`).
    public var serverName: String
    /// Authentication policy (guest and/or registered DES accounts).
    public var authPolicy: ARAPAuthPolicy
    /// AT modem state machine mode (`nullModemEmulator`, `physicalModemAnswer`, or `directRawMNP4`).
    public var modemMode: ATModemMode
    /// Advertised baud rate for emulated `CONNECT <baud>` responses.
    public var baudRate: UInt32
    /// Custom AT init command when `modemMode == .physicalModemAnswer`.
    public var physicalModemInit: String
    /// Maximum allowed connection duration in seconds (`0` = unlimited, sent as `0xFFFFFFFF`).
    public var maxConnectTimeSeconds: UInt32
    /// Link parameters proposed in AR2 / MNP4 `LR` reply.
    public var mnpParameters: MNP4LinkParameters

    public init(
        serverName: String = ARAPConstants.defaultServerName,
        authPolicy: ARAPAuthPolicy = ARAPAuthPolicy(allowGuest: true, users: []),
        modemMode: ATModemMode = .nullModemEmulator,
        baudRate: UInt32 = ARAPConstants.defaultBaudRate,
        physicalModemInit: String = "ATZ\r",
        maxConnectTimeSeconds: UInt32 = 0,
        mnpParameters: MNP4LinkParameters = .arapDefault
    ) {
        self.serverName = serverName
        self.authPolicy = authPolicy
        self.modemMode = modemMode
        self.baudRate = baudRate
        self.physicalModemInit = physicalModemInit
        self.maxConnectTimeSeconds = maxConnectTimeSeconds
        self.mnpParameters = mnpParameters
    }
}

// MARK: - Live Client Snapshot

/// Lifecycle phase of a single ARAP or PPP dial-in session.
public enum ARAPSessionPhase: String, Codable, Equatable, Sendable {
    case awaitingCarrier = "Awaiting Carrier"
    case detectingProtocol = "Detecting Protocol"
    case mnpNegotiation = "MNP4 Handshake"
    case lcpNegotiation = "LCP Handshake"
    case versionNegotiation = "ARAP Version"
    case authenticating = "Authenticating"
    case ipcpNegotiation = "IPCP Negotiating"
    case configuring = "Configuring"
    case active = "Connected"
    case disconnected = "Disconnected"
}

/// Immutable snapshot of an active or recently connected ARAP or PPP dial-in client for CLI, Platinum GUI, and MCP.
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
    /// Negotiated dial-in protocol (`.arap` or `.ppp`).
    public let dialInProtocol: DialInProtocol
    /// Assigned IPv4 address for PPP dial-in clients (or `nil` for ARAP / pre-IPCP).
    public let assignedIPv4: IPv4Address?
    /// Authentication method label (`"DES"`, `"PAP"`, `"CHAP-MD5"`, `"Guest"`), if determined.
    public let authMethod: String?

    /// Formatted client address (`"192.168.200.10"` for PPP, `"500.2"` for ARAP, or `"—"` prior to assignment).
    public var addressDisplay: String {
        switch dialInProtocol {
        case .ppp:
            return assignedIPv4?.description ?? "—"
        case .arap:
            guard let addr = assignedAddress else { return "—" }
            return "\(addr.network).\(addr.node)"
        }
    }

    /// Compact protocol badge label (`"PPP"`, `"ARAP 2.0"`, `"ARAP 1.0"`, or active handshake phase).
    public var protocolDisplay: String {
        switch dialInProtocol {
        case .ppp:
            return "PPP"
        case .arap:
            return arapVersion?.displayName ?? (phase == .detectingProtocol ? "Auto" : "ARAP")
        }
    }

    /// Display user label (`"Guest"` or registered username).
    public var userDisplay: String {
        if !username.isEmpty { return username }
        if isGuest { return "Guest" }
        return "Negotiating..."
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
        txBytes: UInt64,
        dialInProtocol: DialInProtocol = .arap,
        assignedIPv4: IPv4Address? = nil,
        authMethod: String? = nil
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
        self.dialInProtocol = dialInProtocol
        self.assignedIPv4 = assignedIPv4
        self.authMethod = authMethod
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

/// Actor managing a single authentic Classic Mac OS ARAP 1.0/2.0 dial-in client session
/// over a `SerialByteStream` (`OTLib_AR2.pef` & `OTLib_ARAP.pef`).
public actor ARAPSession {
    /// Post-ACK lifecycle hook attached to an outbound reliable internal command.
    private enum InternalAckAction {
        case none
        /// Triggered when the client ACKs the final `0x0008 ZONELISTINFO` packet (`FUN_10007354`).
        case activateSession
        /// Triggered when the client ACKs a fatal `0x0005 AUTH_RESULT` (`retryAction = 1`).
        case disconnectAfterAck
    }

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
    /// `true` once AR2/MNP4 establishes and until the 22-byte Startup Greeting (`0x0001`/`0x0002`)
    /// completes (`OTLib_ARAP.pef` `FUN_10005c4c`).
    private var awaitingStartupGreeting: Bool = false

    /// Reliable internal control sequence state (`OTLib_ARAP.pef` `FUN_10006c4c`, `FUN_10006c80`, `FUN_10006f4c`).
    private var txInternalSeq: UInt8 = 0
    private var rxExpectedInternalSeq: UInt8 = 0
    private var inFlightInternal: (seq: UInt8, packet: ARAPPacket, action: InternalAckAction, retries: Int)?
    private var pendingInternalQueue: [(message: ARAPInternalMessage, action: InternalAckAction)] = []
    private var internalRetransmitTask: Task<Void, Never>?
    private var tickleTask: Task<Void, Never>?
    /// Drives the MNP4 `T401`/`T403` timers.
    private var linkTimerTask: Task<Void, Never>?

    /// Bytes waiting for the write in progress, kept in order.
    private var outbox = Data()
    private var isWriting = false
    /// Most bytes in `outbox` before a peer that does not read is disconnected. The MNP4
    /// window bounds `LT` frames, but not the acknowledgements a flooding peer triggers.
    static let maxOutboxBytes = 262_144

    private var username: String = ""
    private var isGuest: Bool = false
    private var negotiatedVersion: ARAPVersion?
    private var serverChallenge: Data?
    /// Challenges sent again because the client asked with AUTH_RETRY.
    private var authChallengesSent = 0
    private static let maxAuthRetries = 10
    private var zoneListSent = false
    private var assignment: ARAPNodeAssignment?
    private var connectSpeed: UInt32?
    /// When the call began to count: once the user is in. Until then, when this session was made, which on a
    /// serial port may be hours before anyone calls.
    private var connectedAt = Date()
    /// Failed logins of this caller over all its sessions.
    private let loginThrottle: LoginThrottle

    private var rxPackets: UInt64 = 0
    private var txPackets: UInt64 = 0
    private var rxBytes: UInt64 = 0
    private var txBytes: UInt64 = 0

    private var runTask: Task<Void, Never>?
    private var isStopped = false

    /// Create a session on `stream`.
    ///
    /// - Parameter initialConnectSpeed: The line speed, if a modem had already connected before this
    ///   session got the stream. The MNP4 retransmit timer depends on it.
    public init(
        id: String = UUID().uuidString,
        stream: any SerialByteStream,
        configuration: ARAPSessionConfiguration = ARAPSessionConfiguration(),
        routerBridge: (any ARAPSessionRouterBridge)? = nil,
        initialConnectSpeed: UInt32? = nil,
        loginThrottle: LoginThrottle = LoginThrottle(),
        onUpdate: (@Sendable (ARAPClientSnapshot) -> Void)? = nil,
        onEnded: (@Sendable (String) -> Void)? = nil
    ) {
        self.id = id
        self.stream = stream
        self.configuration = configuration
        self.routerBridge = routerBridge
        self.connectSpeed = initialConnectSpeed
        self.loginThrottle = loginThrottle
        self.onUpdate = onUpdate
        self.onEnded = onEnded
        self.modem = ATModemResponder(
            mode: configuration.modemMode,
            advertisedBaudRate: configuration.baudRate,
            physicalInitCommand: configuration.physicalModemInit
        )
        self.mnpLink = MNP4LinkStateMachine(localParameters: configuration.mnpParameters)
        self.phase = .awaitingCarrier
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

    private var isStarting = false

    /// Start processing the underlying serial/TCP byte stream until disconnect or cancellation.
    public func start() async throws {
        guard runTask == nil, !isStarting, !isStopped else { return }
        isStarting = true
        defer { isStarting = false }

        try await stream.open()
        guard !isStopped else {
            await stream.close()
            return
        }

        // Send physical modem init command if configured for real-modem answer mode.
        let initBytes = modem.initialOutboundBytes()
        if !initBytes.isEmpty {
            try await sendRawBytes(initBytes)
        }
        guard !isStopped else {
            await stream.close()
            return
        }

        notifyUpdate()
        let incoming = await stream.incomingBytes()
        guard !isStopped else {
            await stream.close()
            return
        }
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
        linkTimerTask = Task { [weak self] in
            let clock = ContinuousClock()
            var last = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { break }
                let now = clock.now
                // Capped far above every timer, because a suspended process can miss weeks and
                // `Int` has 32 bits on WASI.
                let elapsed = min((now - last) / .milliseconds(1), 3_600_000)
                last = now
                await self.advanceLinkTimers(milliseconds: Int(elapsed))
            }
        }
    }

    /// Run the MNP4 retransmit and inactivity timers (`OTLib_AR2.pef` `FUN_10001210`).
    private func advanceLinkTimers(milliseconds: Int) async {
        guard !isStopped else { return }
        let step = mnpLink.advanceTimers(
            milliseconds: milliseconds,
            bitsPerSecond: connectSpeed ?? configuration.baudRate
        )
        await sendFrames(step.framesToSend)
        if let reason = step.disconnectedReason {
            sessionLogger.info("ARAP session \(id) AR2/MNP4 link lost (LD reason 0x\(String(reason, radix: 16)))")
            await finishSession(sendDisconnect: false)
        }
    }

    /// Wait until this session finishes (useful for single-line serial re-arming and tests).
    public func waitForCompletion() async {
        await runTask?.value
    }

    /// Gracefully disconnect the client via Apple AR2 / MNP4 `LD` (`OTLib_ARAP.pef` `FUN_10004b14`),
    /// release the virtual AppleTalk node, and close the underlying byte stream.
    ///
    /// Note: ARAP has **NO** `0x000A` Disconnect command (`0x000A` is `TIMELEFT`); clean
    /// session teardown is always signaled at the AR2/MNP4 layer via `LD`.
    public func stop(reason: ARAPResultCode = .serverDisconnect, message: String = "Server shutting down") async {
        _ = reason
        _ = message
        guard !isStopped else { return }
        await finishSession(sendDisconnect: true)
    }

    /// Transmit an outbound AppleTalk `DDPDatagram` from `AppleTalkRouter` to this dial-in Mac
    /// using authentic `[0x50, 0x00, 0x00, 0x02]` + Long DDP framing (`OTLib_ARAP.pef` `FUN_1000533c`).
    public func sendOutboundDDP(_ datagram: DDPDatagram) async {
        guard phase == .active, !isStopped else { return }
        let packet = ARAPDataPacket.encode(datagram: datagram)
        // DDP is best effort: drop the datagram when the line is too far behind.
        guard mnpLink.canQueue(packet.encodeFramed().count) else { return }
        txPackets &+= 1
        sessionLogger.debug("ARAP session \(id) TX DDP \(datagram.source) -> \(datagram.destination) type=\(DDPHelper.protocolTypeName(datagram.protocolType))(\(datagram.protocolType)) len=\(datagram.payload.count)")
        await sendARAPPacket(packet)
        notifyUpdate()
    }

    // MARK: - Inbound Byte Processing

    private func handleIncomingChunk(_ chunk: Data) async {
        guard !isStopped, !chunk.isEmpty else { return }
        rxBytes &+= UInt64(chunk.count)

        if modem.state != .onlineData {
            let rxPreview = Self.formatModemPreview(chunk)
            sessionLogger.debug("ARAP session \(id) modem RX (\(chunk.count)B): \(rxPreview)")
            let modemStep = modem.feed(chunk)
            if !modemStep.bytesToSend.isEmpty {
                let txPreview = Self.formatModemPreview(modemStep.bytesToSend)
                sessionLogger.debug("ARAP session \(id) modem TX (\(modemStep.bytesToSend.count)B): \(txPreview)")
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

        // Without modem commands, a call begins with the first bytes.
        if phase == .awaitingCarrier {
            phase = .mnpNegotiation
            notifyUpdate()
        }
        await feedMNP4Bytes(chunk)
    }

    private func feedMNP4Bytes(_ bytes: Data) async {
        let events = framer.feed(bytes)
        for event in events {
            switch event {
            case .error(let err):
                sessionLogger.debug("ARAP session \(id) AR2/MNP4 framing error: \(err)")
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
            sessionLogger.debug("ARAP session \(id) invalid AR2/MNP4 LPDU: \(error)")
            return
        }

        let step = mnpLink.handleIncoming(lpdu)
        await sendFrames(step.framesToSend)

        if step.linkEstablished {
            // OTLib_AR2.pef FUN_10002e04 -> OTLib_ARAP.pef FUN_10005c4c:
            // AR2 3-way LR -> LR -> LA handshake complete. Wait for the client's mandatory
            // 22-byte Startup Greeting (0x0001, 0x0000, version, "\x0dRemote Access")
            // before transmitting SRVRVERSION (0x0001).
            await forgetEarlierCall()
            guard !isStopped else { return }
            awaitingStartupGreeting = true
            phase = .versionNegotiation
            sessionLogger.info("ARAP session \(id) AR2/MNP4 established (k=\(mnpLink.negotiatedParameters.windowSize), N401=\(mnpLink.negotiatedParameters.maxInfoLength)); awaiting 22-byte startup greeting")
            notifyUpdate()
        }

        for userChunk in step.deliveredData {
            do {
                let rawPackets = try arapReassembler.feedRawPackets(userChunk)
                for rawPacket in rawPackets {
                    await handleRawARAPPacket(rawPacket)
                    if isStopped { return }
                }
            } catch {
                sessionLogger.warning("ARAP session \(id) stream reassembly error: \(error)")
                await finishSession(sendDisconnect: true)
                return
            }
        }

        if let reason = step.disconnectedReason {
            sessionLogger.info("ARAP session \(id) received AR2/MNP4 LD (reason 0x\(String(reason, radix: 16)))")
            await finishSession(sendDisconnect: false)
        }
    }

    /// Starts from the beginning. Over a null-modem cable, a Mac that crashed calls again without an `LD`, and
    /// then the link comes up a second time in one session.
    private func forgetEarlierCall() async {
        arapReassembler = ARAPStreamReassembler()
        internalRetransmitTask?.cancel()
        internalRetransmitTask = nil
        tickleTask?.cancel()
        tickleTask = nil
        inFlightInternal = nil
        pendingInternalQueue.removeAll()
        username = ""
        isGuest = false
        negotiatedVersion = nil
        serverChallenge = nil
        authChallengesSent = 0
        zoneListSent = false
        if assignment != nil {
            assignment = nil
            await routerBridge?.unregisterSession(sessionID: id)
        }
    }

    // MARK: - Phase 1 Startup Greeting & Outer ARAP Dispatch (`OTLib_ARAP.pef`)

    private func handleRawARAPPacket(_ rawPacket: Data) async {
        guard !isStopped else { return }

        if awaitingStartupGreeting {
            // OTLib_ARAP.pef FUN_10005c4c: validate the 22-byte Startup Greeting, echo it
            // back with packetType patched to 0x0002 (preserving client's version), reset
            // internal sequence numbers to 0 (FUN_10006c4c), and send SRVRVERSION (0x0001).
            do {
                let greeting = try ARAPStartupGreeting.decode(from: rawPacket)
                let reply = ARAPStartupGreeting(
                    packetType: .reply,
                    result: 0,
                    version: greeting.version,
                    protocolString: greeting.protocolString
                )
                await sendRawARAPPacket(reply.encodeRaw())

                awaitingStartupGreeting = false
                txInternalSeq = 0
                rxExpectedInternalSeq = 0
                inFlightInternal = nil
                pendingInternalQueue.removeAll()

                sessionLogger.info("ARAP session \(id) startup greeting verified (\(greeting.version.displayName)); sending SRVRVERSION")
                // OTLib_ARAP.pef FUN_1000af38 -> FUN_10009d9c: immediately transmit SRVRVERSION.
                await enqueueInternal(.serverVersion(
                    ARAPServerVersionMessage(lowestVersion: .v1_0, highestVersion: .v2_0)
                ))
                notifyUpdate()
            } catch {
                sessionLogger.warning("ARAP session \(id) invalid 22-byte startup greeting: \(error)")
                await finishSession(sendDisconnect: true)
            }
            return
        }

        let packet: ARAPPacket
        do {
            packet = try ARAPPacket.decodeRaw(rawPacket)
        } catch {
            sessionLogger.debug("ARAP session \(id) empty ARAP packet")
            return
        }

        await handleARAPPacket(packet)
    }

    private func handleARAPPacket(_ packet: ARAPPacket) async {
        guard !isStopped else { return }

        // OTLib_ARAP.pef FUN_10005820: bit 6 (0x40) CLEAR = Internal Control (0x10);
        // bit 6 (0x40) SET = AppleTalk Data (0x50).
        if packet.isInternal {
            await handleInternalPacket(packet)
            return
        }

        // AppleTalk Data Packet (flags = 0x50, OTLib_ARAP.pef FUN_1000533c / FUN_10005820)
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
            sessionLogger.debug("ARAP session \(id) RX DDP \(datagram.source) -> \(datagram.destination) type=\(DDPHelper.protocolTypeName(datagram.protocolType))(\(datagram.protocolType)) len=\(datagram.payload.count)")
            notifyUpdate()
            await routerBridge?.forwardInboundDDP(datagram, fromSessionID: id)
        } catch {
            let bodyHex = Self.formatHexPreview(packet.body.prefix(48))
            sessionLogger.debug("ARAP session \(id) malformed ARAP data packet: \(error) flags=0x\(String(packet.flags, radix: 16)) len=\(packet.body.count) body=[\(bodyHex)]")
        }
    }

    // MARK: - Reliable Stop-and-Wait Internal Control Layer (`OTLib_ARAP.pef` `FUN_10006c80` / `FUN_10006f4c` / `FUN_10007120`)

    private func handleInternalPacket(_ packet: ARAPPacket) async {
        let seq: UInt8
        let message: ARAPInternalMessage
        do {
            (seq, message) = try ARAPInternalMessage.decode(from: packet)
        } catch {
            sessionLogger.warning("ARAP session \(id) failed to decode internal packet: \(error)")
            return
        }

        // 0x0000 INTERNAL_ACK: retire matching in-flight command and advance stop-and-wait FIFO.
        if case .ack = message {
            if let inFlight = inFlightInternal, inFlight.seq == seq {
                internalRetransmitTask?.cancel()
                internalRetransmitTask = nil
                inFlightInternal = nil

                switch inFlight.action {
                case .none:
                    break
                case .activateSession:
                    await activateSessionAfterZoneListAck()
                case .disconnectAfterAck:
                    await finishSession(sendDisconnect: true)
                    return
                }
                await flushNextInternalCommand()
            }
            return
        }

        // OTLib_ARAP.pef FUN_10006c80 & FUN_10007120:
        // Validate rxExpectedInternalSeq; send immediate 4-byte [0x10, seq, 0x00, 0x00] ACK
        // (which does NOT increment txInternalSeq) for expected or immediately-prior duplicate seq.
        if seq == rxExpectedInternalSeq {
            let ackPkt = ARAPInternalMessage.ack.encodePacket(sequenceNumber: seq)
            await sendARAPPacket(ackPkt)
            rxExpectedInternalSeq = rxExpectedInternalSeq &+ 1
            await handleInternalMessage(message)
        } else if seq == rxExpectedInternalSeq &- 1 {
            // Duplicate retransmission from peer: re-ACK without re-dispatching (FUN_10006c80).
            let ackPkt = ARAPInternalMessage.ack.encodePacket(sequenceNumber: seq)
            await sendARAPPacket(ackPkt)
        } else {
            sessionLogger.debug("ARAP session \(id) dropping out-of-sequence internal cmd seq=\(seq) expected=\(rxExpectedInternalSeq)")
        }
    }

    /// Enqueue an outbound ARAP internal control message onto the stop-and-wait reliable FIFO
    /// (`OTLib_ARAP.pef` `FUN_10006f4c`).
    private func enqueueInternal(_ message: ARAPInternalMessage, onAck action: InternalAckAction = .none) async {
        guard !isStopped else { return }
        pendingInternalQueue.append((message: message, action: action))
        await flushNextInternalCommand()
    }

    /// Transmit the head of `pendingInternalQueue` if no internal command is currently awaiting ACK.
    private func flushNextInternalCommand() async {
        guard !isStopped, inFlightInternal == nil, !pendingInternalQueue.isEmpty else { return }
        let next = pendingInternalQueue.removeFirst()
        let seq = txInternalSeq
        txInternalSeq = txInternalSeq &+ 1
        let packet = next.message.encodePacket(sequenceNumber: seq)
        inFlightInternal = (seq: seq, packet: packet, action: next.action, retries: 0)
        sessionLogger.debug("ARAP session \(id) TX internal seq=\(seq) msg=\(next.message)")
        await sendARAPPacket(packet)
        startInternalRetransmitTimer(forSeq: seq)
    }

    /// Arm the 2,000 ms stop-and-wait retransmission loop (`OTLib_ARAP.pef` `FUN_10006f4c`,
    /// up to 120 retries per `FUN_10007318`).
    private func startInternalRetransmitTimer(forSeq seq: UInt8) {
        internalRetransmitTask?.cancel()
        internalRetransmitTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(ARAPConstants.internalRetransmitIntervalMilliseconds))
                guard !Task.isCancelled, let self else { break }
                let keepGoing = await self.handleInternalRetransmitTick(expectedSeq: seq)
                if !keepGoing { break }
            }
        }
    }

    private func handleInternalRetransmitTick(expectedSeq: UInt8) async -> Bool {
        guard !isStopped, var inFlight = inFlightInternal, inFlight.seq == expectedSeq else {
            return false
        }
        inFlight.retries += 1
        if inFlight.retries > ARAPConstants.internalMaxRetries {
            sessionLogger.warning("ARAP session \(id) internal command seq=\(expectedSeq) exceeded \(ARAPConstants.internalMaxRetries) retries; disconnecting")
            await finishSession(sendDisconnect: true)
            return false
        }
        inFlightInternal = inFlight
        sessionLogger.debug("ARAP session \(id) retransmit internal seq=\(expectedSeq) retry=\(inFlight.retries)")
        await sendARAPPacket(inFlight.packet)
        return true
    }

    // MARK: - ARAP Control State Machine (`OTLib_ARAP.pef` `FUN_1000af38..FUN_1000cc48`)

    private func handleInternalMessage(_ message: ARAPInternalMessage) async {
        switch message {
        case .remoteVersion(let msg):
            // State 0x0e -> 0x0f (FUN_1000befc, FUN_10008b64)
            guard phase == .versionNegotiation else { return }
            guard msg.result == 0 else {
                sessionLogger.info("ARAP session \(id) client reported version mismatch (\(msg.result))")
                await finishSession(sendDisconnect: true)
                return
            }
            negotiatedVersion = msg.chosenVersion
            phase = .authenticating
            await sendFreshAuthChallenge()

        case .authRequest(let msg):
            // State 0x0f -> 0x10 (FUN_1000bff8, FUN_10008c10)
            guard phase == .authenticating, let challenge = serverChallenge else { return }
            // One answer per challenge: a second try needs a new one (AUTH_RETRY).
            serverChallenge = nil
            await processAuthRequest(msg, serverChallenge: challenge)

        case .authRetry(let msg):
            // State 0x11 -> 0x0f on retry (0) or teardown on cancel (1) (FUN_1000908c)
            guard phase == .authenticating else { return }
            if msg.result == 0 {
                // Challenges are queued until the client acknowledges them, so limit how many it can ask for.
                authChallengesSent += 1
                guard authChallengesSent <= Self.maxAuthRetries else {
                    sessionLogger.info("ARAP session \(id) asked for too many login challenges; disconnecting")
                    await finishSession(sendDisconnect: true)
                    return
                }
                await sendFreshAuthChallenge()
            } else {
                await finishSession(sendDisconnect: true)
            }

        case .startInfoFromRemote(let msg):
            // State 0x14 -> 0x15 -> 0x16 (FUN_1000c694, FUN_10009114, FUN_10009578)
            guard phase == .configuring, let assignment else { return }
            // OTLib_ARAP.pef FUN_10009114 rejects STARTINFOFROMREMOTE when opt1 >= 2 && opt2 == 0.
            if msg.option1 >= 2 && msg.option2 == 0 {
                sessionLogger.warning("ARAP session \(id) rejected STARTINFOFROMREMOTE (opt1=\(msg.option1), opt2=\(msg.option2))")
                await finishSession(sendDisconnect: true)
                return
            }
            // The session becomes active when the client acknowledges the last part, so a client that repeats
            // STARTINFOFROMREMOTE before that would queue the whole list again.
            guard !zoneListSent else { return }
            zoneListSent = true
            await sendZoneList(for: assignment)

        case .tickle:
            // OTLib_ARAP.pef FUN_10009480: server does NOT send a TICKLE in reply to client's
            // TICKLE (the 4-byte INTERNAL_ACK already acknowledged it in handleInternalPacket).
            break

        case .ack, .serverVersion, .authChallenge, .authResult, .startInfoFromServer,
             .zoneListInfo, .timeLeft, .timeReset, .serverFeatureInfo:
            // Server-to-client messages (or already handled); ignore if echoed by peer.
            break
        }
    }

    private func sendFreshAuthChallenge() async {
        let challenge = ARAPAuthCrypto.generateChallenge()
        serverChallenge = challenge
        await enqueueInternal(.authChallenge(
            ARAPAuthChallengeMessage(
                authType: 1,
                serverRand: challenge,
                serverAccessFlags: configuration.authPolicy.serverAccessFlags
            )
        ))
        notifyUpdate()
    }

    /// Authenticate a client `AUTH_REQUEST` (`0x0004`, Guest or DES `byte << 1` mutual
    /// challenge-response) per `OTLib_ARAP.pef` `FUN_10008c10` & `FUN_10008ec8`.
    private func processAuthRequest(_ msg: ARAPAuthRequestMessage, serverChallenge: Data) async {
        guard msg.result == 0 else {
            await finishSession(sendDisconnect: true)
            return
        }

        if msg.isGuest {
            guard configuration.authPolicy.allowGuest else {
                // OTLib_ARAP.pef FUN_10008c10: returns -5826 (0xE93E) with retryAction = 1.
                await enqueueInternal(
                    .authResult(ARAPAuthResultMessage(
                        resultCode: .guestNotAllowed,
                        retryAction: .failDisconnect
                    )),
                    onAck: .disconnectAfterAck
                )
                return
            }

            isGuest = true
            username = "Guest"
            await completeAuthenticationAndSendStartInfo(
                encryptedClientRand: Data(repeating: 0, count: ARAPConstants.desBlockLength)
            )
            return
        }

        // Registered user DES (byte << 1) mutual challenge-response authentication.
        //
        // Mac OS answers an unknown name with -5821 (0xE943, OTLib_ARAP.pef FUN_1000c170) and a wrong
        // password with -5822. Here both get -5822, after the same work, so that a caller cannot find out
        // which names exist. One that failed too often gets it whatever it sends.
        let account = configuration.authPolicy.account(forUsername: msg.username)
        do {
            let matches = try ARAPAuthCrypto.verifyResponse(
                msg.encryptedServerRand,
                forChallenge: serverChallenge,
                password: account?.password ?? ""
            )
            let isLockedOut = loginThrottle.isLockedOut(stream.callerKey)
            guard let account, matches, !isLockedOut else {
                loginThrottle.failed(stream.callerKey)
                // OTLib_ARAP.pef FUN_10008ec8: -5822 (0xE942) bad password.
                await enqueueInternal(
                    .authResult(ARAPAuthResultMessage(
                        resultCode: .invalidCredentials,
                        retryAction: .failDisconnect
                    )),
                    onAck: .disconnectAfterAck
                )
                return
            }

            // Mutual authentication: encrypt clientRand with the same 1-bit-shifted password DES key.
            let encClientRand = try ARAPAuthCrypto.computeResponse(
                challenge: msg.clientRand,
                password: account.password
            )
            isGuest = false
            username = account.username
            await completeAuthenticationAndSendStartInfo(encryptedClientRand: encClientRand)
        } catch {
            await enqueueInternal(
                .authResult(ARAPAuthResultMessage(
                    resultCode: .invalidCredentials,
                    retryAction: .failDisconnect
                )),
                onAck: .disconnectAfterAck
            )
        }
    }

    /// Allocate the client's virtual AppleTalk node and enqueue the authentic post-auth
    /// sequence (`OTLib_ARAP.pef` `FUN_10008ec8`):
    /// 1. `0x0005 AUTH_RESULT` (`result = 0`, `encClientRand`, `retryAction = 0`)
    /// 2. `0x000D SERVER_FEATURE_INFO` (24 B, ARAP 2.0 only)
    /// 3. `0x0006 STARTINFOFROMSERVER` (100 B, `sendBufSz = recvBufSz = 0` disabling Smart Buffering)
    /// Then enter `.configuring` (state `0x14`) awaiting client's `0x0007 STARTINFOFROMREMOTE`.
    private func completeAuthenticationAndSendStartInfo(encryptedClientRand: Data) async {
        let nodeAssignment: ARAPNodeAssignment
        if let bridge = routerBridge {
            guard let allocated = await bridge.registerSession(
                sessionID: id,
                preferredNode: 0,
                deliverOutbound: { [weak self] datagram in
                    await self?.sendOutboundDDP(datagram)
                }
            ) else {
                await enqueueInternal(
                    .authResult(ARAPAuthResultMessage(
                        resultCode: .noNodeAvailable,
                        retryAction: .failDisconnect
                    )),
                    onAck: .disconnectAfterAck
                )
                return
            }
            nodeAssignment = allocated
        } else {
            // Standalone fallback (used when testing ARAPSession without a router bridge).
            nodeAssignment = ARAPNodeAssignment(
                clientAddress: AppleTalkAddress(network: ARAPConstants.defaultNetwork, node: 2, socket: 0),
                serverAddress: AppleTalkAddress(network: ARAPConstants.defaultNetwork, node: 1, socket: 0),
                netRangeStart: ARAPConstants.defaultNetwork,
                netRangeEnd: ARAPConstants.defaultNetwork,
                defaultZone: ARAPConstants.defaultZone,
                allZones: [ARAPConstants.defaultZone]
            )
        }

        assignment = nodeAssignment
        phase = .configuring

        // 1. AUTH_RESULT (0x0005)
        await enqueueInternal(.authResult(ARAPAuthResultMessage(
            resultCode: .ok,
            encryptedClientRand: encryptedClientRand,
            retryAction: .ok
        )))

        // 2. SERVER_FEATURE_INFO (0x000D, 24 B) — required on ARAP 2.0 right after AUTH_RESULT
        //    (OTLib_ARAP.pef FUN_1000a18c / FUN_100084b0); omitted on ARAP 1.0.
        if negotiatedVersion != .v1_0 {
            await enqueueInternal(.serverFeatureInfo(ARAPServerFeatureInfoMessage()))
        }

        // 3. STARTINFOFROMSERVER (0x0006, 100 B) — sendBufSz = recvBufSz = 0 cleanly disables
        //    Smart Buffering so both peers exchange plain [0x50, 0x00, 0x00, 0x02] + Long DDP
        //    (OTLib_ARAP.pef FUN_1000a3c8, FUN_10004884).
        let timeLimit = effectiveConnectTimeLimit
        await enqueueInternal(.startInfoFromServer(ARAPStartInfoFromServerMessage(
            sendBufferSize: 0,
            receiveBufferSize: 0,
            serverNetwork: nodeAssignment.serverAddress.network,
            serverNode: UInt16(nodeAssignment.serverAddress.node),
            connectTimeLimitSeconds: timeLimit,
            appearNetwork: nodeAssignment.clientAddress.network,
            appearNode: UInt16(nodeAssignment.clientAddress.node),
            serverZone: nodeAssignment.defaultZone,
            serverName: configuration.serverName,
            option1: 1,
            option2: 1
        )))

        notifyUpdate()
    }

    /// Transmit one or more `0x0008 ZONELISTINFO` packets (`OTLib_ARAP.pef` `FUN_10009578`,
    /// `FUN_1000a738`), activating the session once the client ACKs the final (`isLast = 1`) chunk.
    private func sendZoneList(for nodeAssignment: ARAPNodeAssignment) async {
        let zones = nodeAssignment.allZones.isEmpty ? [nodeAssignment.defaultZone] : nodeAssignment.allZones
        // Each zone Pascal string is at most 33 bytes; 14 zones fits comfortably inside a 500B packet.
        let chunkSize = 14
        var offset = 0
        while offset < zones.count {
            let end = min(offset + chunkSize, zones.count)
            let chunk = Array(zones[offset..<end])
            let isLast = (end >= zones.count)
            await enqueueInternal(
                .zoneListInfo(ARAPZoneListMessage(isLast: isLast, zones: chunk)),
                onAck: isLast ? .activateSession : .none
            )
            offset = end
        }
    }

    /// Transition to `.active` (state `0x17`), enable AppleTalk DDP data phase, send the
    /// initial `0x0009 TICKLE`, and arm the 20,000 ms periodic tickle timer (`FUN_1000cc48`).
    private func activateSessionAfterZoneListAck() async {
        guard !isStopped, let assignment else { return }
        phase = .active
        connectedAt = Date()
        sessionLogger.info("ARAP session \(id) active as \(userDisplayForLog) at \(assignment.clientAddress.network).\(assignment.clientAddress.node) (zone '\(assignment.defaultZone)')")
        notifyUpdate()

        // OTLib_ARAP.pef FUN_1000cc48: immediately emit initial TICKLE and schedule every 20s.
        let serverNet = assignment.serverAddress.network
        let timeLimit = effectiveConnectTimeLimit
        await enqueueInternal(.tickle(ARAPTickleMessage(network: serverNet, timeLeftSeconds: timeLimit)))
        startTickleTimer(serverNetwork: serverNet)
    }

    private func startTickleTimer(serverNetwork: UInt16) {
        tickleTask?.cancel()
        tickleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(ARAPConstants.tickleIntervalMilliseconds))
                guard !Task.isCancelled, let self else { break }
                let stillActive = await self.sendPeriodicTickle(serverNetwork: serverNetwork)
                if !stillActive { break }
            }
        }
    }

    private func sendPeriodicTickle(serverNetwork: UInt16) async -> Bool {
        guard !isStopped, phase == .active else { return false }
        let remaining = remainingConnectTimeSeconds()
        if let rem = remaining {
            if rem == 0 {
                sessionLogger.info("ARAP session \(id) connect time limit reached; disconnecting via AR2 LD")
                await finishSession(sendDisconnect: true)
                return false
            }
            // OTLib_ARAP.pef FUN_1000a968: emit TIMELEFT (0x000A) warning when < 141s (0x8d) remain.
            if rem < ARAPConstants.timeLeftWarningThresholdSeconds {
                await enqueueInternal(.timeLeft(ARAPTimeLeftMessage(secondsRemaining: rem)))
            }
            await enqueueInternal(.tickle(ARAPTickleMessage(network: serverNetwork, timeLeftSeconds: rem)))
        } else {
            await enqueueInternal(.tickle(ARAPTickleMessage(
                network: serverNetwork,
                timeLeftSeconds: ARAPConstants.unlimitedConnectTime
            )))
        }
        return true
    }

    private var effectiveConnectTimeLimit: UInt32 {
        configuration.maxConnectTimeSeconds == 0
            ? ARAPConstants.unlimitedConnectTime
            : configuration.maxConnectTimeSeconds
    }

    private func remainingConnectTimeSeconds() -> UInt32? {
        guard configuration.maxConnectTimeSeconds > 0 else { return nil }
        let elapsed = UInt32(max(0, Int(Date().timeIntervalSince(connectedAt))))
        return elapsed >= configuration.maxConnectTimeSeconds
            ? 0
            : (configuration.maxConnectTimeSeconds - elapsed)
    }

    private var userDisplayForLog: String {
        isGuest ? "Guest" : username
    }

    // MARK: - Outbound Helpers & Cleanup

    private func sendRawARAPPacket(_ rawPayload: Data) async {
        let framedARAP = ARAPStreamReassembler.frameRawPacket(rawPayload)
        await sendFrames(mnpLink.enqueueUserData(framedARAP))
    }

    private func sendARAPPacket(_ packet: ARAPPacket) async {
        let framedARAP = packet.encodeFramed()
        // Datagrams that do not fit are dropped before. Control messages can't be, and only pile up when the caller
        // keeps sending but accepts nothing.
        guard mnpLink.canQueue(framedARAP.count, isControl: true) else {
            sessionLogger.info("ARAP session \(id) caller accepts no data; disconnecting")
            await finishSession(sendDisconnect: false)
            return
        }
        await sendFrames(mnpLink.enqueueUserData(framedARAP))
    }

    /// Send framed LPDUs as one write.
    private func sendFrames(_ frames: [Data]) async {
        try? await sendRawBytes(Data(frames.joined()))
    }

    /// Write `data` after everything sent before it.
    ///
    /// The actor can start another send while a write is suspended. `LT` frames must reach the
    /// peer in sequence order (Go-Back-N discards any other), so there is only one writer and
    /// the others append to `outbox`.
    func sendRawBytes(_ data: Data) async throws {
        guard !data.isEmpty, !isStopped else { return }
        txBytes &+= UInt64(data.count)
        outbox.append(data)
        guard !isWriting else {
            if outbox.count > Self.maxOutboxBytes {
                sessionLogger.info("ARAP session \(id) peer stopped reading; disconnecting")
                await finishSession(sendDisconnect: false)
            }
            return
        }
        isWriting = true
        defer { isWriting = false }
        while !outbox.isEmpty, !isStopped {
            let next = outbox
            outbox = Data()
            try await stream.write(next)
        }
    }

    private func finishSession(sendDisconnect: Bool) async {
        guard !isStopped else { return }
        isStopped = true
        internalRetransmitTask?.cancel()
        internalRetransmitTask = nil
        tickleTask?.cancel()
        tickleTask = nil
        linkTimerTask?.cancel()
        linkTimerTask = nil
        inFlightInternal = nil
        pendingInternalQueue.removeAll()

        // OTLib_ARAP.pef FUN_10004b14: disconnect is signaled at the AR2/MNP4 layer via LD.
        var finalBytes = Data()
        if sendDisconnect && (mnpLink.state == .established || mnpLink.state == .waitLA) {
            finalBytes = mnpLink.disconnect(reason: .userInitiated)
            txBytes &+= UInt64(finalBytes.count)
        }
        phase = .disconnected
        await routerBridge?.unregisterSession(sessionID: id)
        await stream.close(afterWriting: outbox + finalBytes)
        runTask?.cancel()
        runTask = nil
        notifyUpdate()
        onEnded?(id)
    }

    private func notifyUpdate() {
        onUpdate?(snapshot())
    }

    /// Format raw AT modem bytes into a printable WASI-safe diagnostic string escaping CR/LF and non-ASCII bytes.
    private static func formatModemPreview(_ data: Data) -> String {
        var out = ""
        out.reserveCapacity(data.count)
        for byte in data {
            switch byte {
            case 0x0D: out += "\\r"
            case 0x0A: out += "\\n"
            case 0x20...0x7E: out.append(Character(UnicodeScalar(byte)))
            default:
                let hex = String(byte, radix: 16)
                out += hex.count == 1 ? "\\x0\(hex)" : "\\x\(hex)"
            }
        }
        return out
    }

    /// Format a byte slice as lowercase space-separated hex pairs without Foundation `String(format:)`.
    private static func formatHexPreview<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0\(hex)" : hex
        }.joined(separator: " ")
    }
}

extension SerialByteStream {
    /// Who is calling, for ``LoginThrottle``: the IP address without its port, or the serial line.
    var callerKey: String {
        guard deviceDescription.hasPrefix("tcp://"), let port = deviceDescription.lastIndex(of: ":") else {
            return deviceDescription
        }
        return String(deviceDescription[..<port])
    }
}
