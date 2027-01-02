// PPPSession.swift
// ARAPServer
//
// Pure-Swift, WASI-safe Point-to-Point Protocol (PPP) dial-in server session
// actor handling the complete RFC 1661 / RFC 1662 / RFC 1334 / RFC 1994 /
// RFC 1332 / RFC 1877 lifecycle over any `SerialByteStream`:
//   AT Modem Negotiation -> Async HDLC Framing (RFC 1662) ->
//   LCP Link Negotiation (RFC 1661) ->
//   Optional PAP (RFC 1334) or CHAP-MD5 (RFC 1994) Authentication ->
//   IPCP IPv4 & Primary/Secondary DNS Assignment (RFC 1332 / RFC 1877) ->
//   Bidirectional IPv4 Datagram Forwarding (`0x0021`) into `PPPNetworkBridge`
//   (backed on native macOS/Linux by `MacIPGateway.UserspaceNATEngine`).

public import Foundation
import Logging
public import AppleTalkCore
public import MacIPGateway
public import Utilities

private let pppLogger = Logger(label: "com.codebutler.aftertalk.ppp.session")

// MARK: - PPP Configuration, IP Pool & Network Bridge

/// Per-session configuration for `PPPSession`.
public struct PPPSessionConfiguration: Equatable, Sendable {
    /// Server identifier name sent in CHAP Challenge packets and welcome messages.
    public var serverName: String
    /// Shared dial-in authentication policy (guest allowance + registered user accounts).
    public var authPolicy: ARAPAuthPolicy
    /// Explicit or automatic PPP authentication protocol preference (`auto`, `pap`, `chap`, `none`).
    public var authMode: PPPAuthMode
    /// AT modem responder mode (`nullModemEmulator`, `physicalModemAnswer`, or `directRawMNP4`).
    public var modemMode: ATModemMode
    /// Advertised DCE connect speed for emulated `CONNECT <baud>` responses.
    public var baudRate: UInt32
    /// Custom AT init command when `modemMode == .physicalModemAnswer`.
    public var physicalModemInit: String
    /// Local Maximum-Receive-Unit (MRU, default `1500` per RFC 1661 §6.1).
    public var mru: UInt16
    /// Restart timer interval in milliseconds (default `3000` ms per RFC 1661 §4.6).
    public var restartTimerMilliseconds: Int
    /// Milliseconds without a frame from the peer before an LCP Echo-Request is sent
    /// (RFC 1661 §5.8), or `0` to send none.
    public var echoIntervalMilliseconds: Int
    /// Longest time a caller may stay connected, in seconds, or `0` for no limit.
    public var maxConnectTimeSeconds: UInt32

    public init(
        serverName: String = ARAPConstants.defaultServerName,
        authPolicy: ARAPAuthPolicy = ARAPAuthPolicy(allowGuest: true, users: []),
        authMode: PPPAuthMode = .auto,
        modemMode: ATModemMode = .nullModemEmulator,
        baudRate: UInt32 = ARAPConstants.defaultBaudRate,
        physicalModemInit: String = "ATZ\r",
        mru: UInt16 = PPPConstants.defaultMRU,
        restartTimerMilliseconds: Int = PPPConstants.restartTimerMilliseconds,
        echoIntervalMilliseconds: Int = 30_000,
        maxConnectTimeSeconds: UInt32 = 0
    ) {
        self.maxConnectTimeSeconds = maxConnectTimeSeconds
        self.echoIntervalMilliseconds = max(0, echoIntervalMilliseconds)
        self.serverName = serverName
        self.authPolicy = authPolicy
        self.authMode = authMode
        self.modemMode = modemMode
        self.baudRate = baudRate
        self.physicalModemInit = physicalModemInit
        self.mru = max(PPPConstants.minimumMRU, mru)
        self.restartTimerMilliseconds = max(200, restartTimerMilliseconds)
    }
}

/// IPv4 address and DNS assignment handed to a PPP client during IPCP negotiation
/// (RFC 1332 §3.3 & RFC 1877 §1).
public struct PPPIPAssignment: Equatable, Sendable {
    /// IPv4 address assigned to the dial-in PPP peer (IPCP Option 3).
    public let clientIP: IPv4Address
    /// Local gateway IPv4 address advertised by the server (IPCP Option 3).
    public let gatewayIP: IPv4Address
    /// Primary DNS server address advertised via IPCP Option 129 (RFC 1877 §1.1).
    public let primaryDNS: IPv4Address
    /// Optional Secondary DNS server address advertised via IPCP Option 131 (RFC 1877 §1.3).
    public let secondaryDNS: IPv4Address?

    public init(
        clientIP: IPv4Address,
        gatewayIP: IPv4Address,
        primaryDNS: IPv4Address,
        secondaryDNS: IPv4Address? = nil
    ) {
        self.clientIP = clientIP
        self.gatewayIP = gatewayIP
        self.primaryDNS = primaryDNS
        self.secondaryDNS = secondaryDNS
    }
}

/// Pure-Swift, deterministic IPv4 address pool allocator for PPP dial-in clients.
public struct PPPIPAddressPool: Sendable {
    public let subnet: IPv4Subnet
    public let gatewayIP: IPv4Address
    public let poolStart: IPv4Address
    public let poolEnd: IPv4Address
    public let primaryDNS: IPv4Address
    public let secondaryDNS: IPv4Address?

    private var ipBySessionID: [String: IPv4Address] = [:]
    private var sessionIDByIP: [IPv4Address: String] = [:]

    /// Default PPP dial-in subnet (`192.168.200.0/24`) — intentionally distinct from
    /// MacIP's default (`192.168.199.0/24`) so both services can operate simultaneously.
    public static let defaultSubnet = IPv4Subnet(network: IPv4Address(192, 168, 200, 0), prefixLength: 24)!

    public init(
        subnet: IPv4Subnet = PPPIPAddressPool.defaultSubnet,
        gatewayIP: IPv4Address? = nil,
        poolRange: ClosedRange<IPv4Address>? = nil,
        primaryDNS: IPv4Address = .cloudflareDNS,
        secondaryDNS: IPv4Address? = IPv4Address(8, 8, 8, 8)
    ) {
        self.subnet = subnet
        self.gatewayIP = gatewayIP ?? subnet.defaultGateway
        let range = poolRange ?? subnet.defaultDynamicPool
        self.poolStart = range.lowerBound
        self.poolEnd = range.upperBound
        self.primaryDNS = primaryDNS
        self.secondaryDNS = secondaryDNS
    }

    /// Allocate (or return the existing) IPv4 assignment for `sessionID`.
    ///
    /// If `requestedIP` is a usable address within the configured pool that is currently
    /// unallocated (or already held by `sessionID`), that address is honored, in place of one that
    /// the session has already; otherwise the lowest free pool address is allocated.
    public mutating func allocate(
        forSessionID sessionID: String,
        requestedIP: IPv4Address? = nil
    ) -> PPPIPAssignment? {
        if let req = requestedIP,
           !req.isZero,
           req != gatewayIP,
           req >= poolStart,
           req <= poolEnd,
           subnet.isUsableHost(req),
           sessionIDByIP[req] == nil {
            release(sessionID: sessionID)
            ipBySessionID[sessionID] = req
            sessionIDByIP[req] = sessionID
            return PPPIPAssignment(
                clientIP: req,
                gatewayIP: gatewayIP,
                primaryDNS: primaryDNS,
                secondaryDNS: secondaryDNS
            )
        }

        if let existing = ipBySessionID[sessionID] {
            return PPPIPAssignment(
                clientIP: existing,
                gatewayIP: gatewayIP,
                primaryDNS: primaryDNS,
                secondaryDNS: secondaryDNS
            )
        }

        guard poolStart.rawValue <= poolEnd.rawValue else { return nil }
        for raw in poolStart.rawValue...poolEnd.rawValue {
            let candidate = IPv4Address(rawValue: raw)
            if candidate == gatewayIP || !subnet.isUsableHost(candidate) {
                continue
            }
            if sessionIDByIP[candidate] == nil {
                ipBySessionID[sessionID] = candidate
                sessionIDByIP[candidate] = sessionID
                return PPPIPAssignment(
                    clientIP: candidate,
                    gatewayIP: gatewayIP,
                    primaryDNS: primaryDNS,
                    secondaryDNS: secondaryDNS
                )
            }
        }
        return nil
    }

    /// Release the IPv4 address held by `sessionID`, returning the freed address if any.
    @discardableResult
    public mutating func release(sessionID: String) -> IPv4Address? {
        guard let ip = ipBySessionID.removeValue(forKey: sessionID) else {
            return nil
        }
        sessionIDByIP.removeValue(forKey: ip)
        return ip
    }

    /// Look up the session currently holding `ip`.
    public func sessionID(for ip: IPv4Address) -> String? {
        sessionIDByIP[ip]
    }

    /// Count of currently allocated PPP IPv4 leases.
    public var activeLeaseCount: Int {
        ipBySessionID.count
    }
}

/// Gives a `PPPSession` its IP address and takes its packets.
///
/// `PPPNATBridge` does it for real, tests use one in memory.
public protocol PPPNetworkBridge: AnyObject, Sendable {
    /// Allocate an IPv4 address & DNS config for this PPP session and register its outbound sink.
    func allocateIPv4(
        sessionID: String,
        requestedIP: IPv4Address?,
        deliverOutboundIPv4: @escaping @Sendable (Data) async -> Void
    ) async -> PPPIPAssignment?

    /// Release the session's IPv4 address and unregister its outbound sink.
    func releaseIPv4(sessionID: String) async

    /// Forward an inbound raw IPv4 datagram received over PPP protocol `0x0021`.
    func forwardInboundIPv4(_ packetData: Data, fromSessionID sessionID: String) async
}

// MARK: - PPP Session Actor (RFC 1661 / RFC 1662 / RFC 1334 / RFC 1994 / RFC 1332 / RFC 1877)

/// Actor managing a single Classic Mac OS PPP dial-in client session over any `SerialByteStream`.
///
/// Implements:
/// - Hayes AT modem answering / null-modem emulation via `ATModemResponder`
/// - RFC 1662 async HDLC framing with 16-bit CCITT FCS and ACCM byte-stuffing
/// - RFC 1661 LCP negotiation (MRU, ACCM, Magic-Number, Auth-Protocol, PFC, ACFC,
///   Echo-Request/Reply, Protocol-Reject for CCP/ATCP/IPv6CP, Terminate-Request/Ack)
/// - RFC 1334 PAP and RFC 1994 CHAP-MD5 authentication (plus Guest / no-auth mode)
/// - RFC 1332 / RFC 1877 IPCP IPv4 + Primary/Secondary DNS server assignment
/// - Bidirectional IPv4 (`0x0021`) packet forwarding through `PPPNetworkBridge`.
public actor PPPSession {
    public nonisolated let id: String
    public let configuration: PPPSessionConfiguration

    private let stream: any SerialByteStream
    private weak var networkBridge: (any PPPNetworkBridge)?
    private let onUpdate: (@Sendable (ARAPClientSnapshot) -> Void)?
    private let onEnded: (@Sendable (String) -> Void)?

    private var modem: ATModemResponder
    // Server advertises ACCM = 0x0000_0000 (accepts both escaped and unescaped control bytes
    // immediately, avoiding TCP coalescing races when peer follows LCP Ack with PAP/IPCP).
    private var framer = PPPAsyncFramer(txACCM: PPPConstants.defaultACCM, rxACCM: 0x0000_0000)

    // Lifecycle & metrics
    private var phase: ARAPSessionPhase = .awaitingCarrier
    private var username: String = ""
    private var isGuest: Bool = true
    private var authMethod: String?
    private var assignedIP: IPv4Address?
    private var assignment: PPPIPAssignment?
    private var connectSpeed: UInt32?
    /// Failed logins of this caller over all its sessions.
    private let loginThrottle: LoginThrottle
    /// When the call began to count: once the line is up and the user is in. Until then, when this session was
    /// made, which on a serial port may be hours before anyone calls.
    private var connectedAt = Date()
    private var hasBeenActive = false
    private var rxPackets: UInt64 = 0
    private var txPackets: UInt64 = 0
    private var rxBytes: UInt64 = 0
    private var txBytes: UInt64 = 0
    private var lastPublishedAt: ContinuousClock.Instant?
    private var hasUnpublishedTraffic = false

    // LCP state (RFC 1661 §4)
    private var lcpSelfAcked: Bool = false
    private var lcpPeerAcked: Bool = false
    private var lcpOpened: Bool = false
    private var nextLCPID: UInt8 = 1
    private var lastLCPReqID: UInt8 = 0
    private var lcpReqSentAt: Date?
    private var lcpReqRetries: Int = 0
    private var localMagicNumber: UInt32
    private var peerMagicNumber: UInt32 = 0
    private var peerMRU: UInt16 = PPPConstants.defaultMRU
    private var peerACCM: UInt32 = PPPConstants.defaultACCM
    /// The control characters that the peer is asked to escape (RFC 1662 section 7.1): none, until it says
    /// that the line needs some.
    private var proposedACCM: UInt32 = 0
    private var peerRequestedPFC: Bool = false
    private var peerRequestedACFC: Bool = false

    // Server's own LCP Configure-Request proposal toggles (trimmed if peer sends Configure-Reject)
    private var proposeACCM: Bool = true
    private var proposeMagic: Bool = true
    private var proposePFC: Bool = true
    private var proposeACFC: Bool = true
    private var proposeMRU: Bool
    private var proposedAuthProtocol: LCPAuthProtocol?

    // Auth state (PAP RFC 1334 / CHAP-MD5 RFC 1994)
    private var authCompleted: Bool = false
    private var chapChallengeID: UInt8 = 1
    private var chapChallengeValue: Data = Data()
    private var chapSentAt: Date?
    private var chapRetries: Int = 0

    // IPCP state (RFC 1332 §3)
    private var ipcpSelfAcked: Bool = false
    private var ipcpPeerAcked: Bool = false
    private var ipcpOpened: Bool = false
    private var nextIPCPID: UInt8 = 1
    private var lastIPCPReqID: UInt8 = 0
    private var ipcpReqSentAt: Date?
    private var ipcpReqRetries: Int = 0
    private var proposeGatewayIP: Bool = true

    // Tasks & completion waiters
    private var readTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var isStopped = false
    private var completionWaiters: [CheckedContinuation<Void, Never>] = []

    /// When the last valid frame arrived, or the last Echo-Request was sent.
    private var lastKeepaliveAt = Date()
    /// Echo-Requests sent since the last frame from the peer.
    private var unansweredEchoes = 0
    /// Unanswered Echo-Requests after which the caller counts as gone.
    private static let maxUnansweredEchoes = 4

    /// Create a PPP dial-in session over `stream`.
    ///
    /// - Parameters:
    ///   - id: Unique session identifier.
    ///   - stream: Underlying serial or TCP byte stream.
    ///   - configuration: PPP/LCP/auth/modem settings.
    ///   - networkBridge: IPv4 lease pool and NAT packet forwarder.
    ///   - initialConnectSpeed: Optional pre-negotiated baud rate (when carrier was already
    ///     established by `DialInAutoSession`).
    ///   - onUpdate: Live snapshot callback for CLI/GUI/MCP monitoring.
    ///   - onEnded: Cleanup callback invoked once the session terminates.
    public init(
        id: String = UUID().uuidString,
        stream: any SerialByteStream,
        configuration: PPPSessionConfiguration = PPPSessionConfiguration(),
        networkBridge: (any PPPNetworkBridge)? = nil,
        initialConnectSpeed: UInt32? = nil,
        loginThrottle: LoginThrottle = LoginThrottle(),
        onUpdate: (@Sendable (ARAPClientSnapshot) -> Void)? = nil,
        onEnded: (@Sendable (String) -> Void)? = nil
    ) {
        self.id = id
        self.stream = stream
        self.configuration = configuration
        self.networkBridge = networkBridge
        self.onUpdate = onUpdate
        self.onEnded = onEnded
        self.connectSpeed = initialConnectSpeed
        self.loginThrottle = loginThrottle
        self.modem = ATModemResponder(
            mode: configuration.modemMode,
            advertisedBaudRate: configuration.baudRate,
            physicalInitCommand: configuration.physicalModemInit
        )
        // Generate a non-zero 32-bit LCP Magic-Number (RFC 1661 §6.4).
        let randMagic = UInt32.random(in: 1...UInt32.max)
        self.localMagicNumber = randMagic
        self.proposeMRU = (configuration.mru != PPPConstants.defaultMRU)
        self.proposedAuthProtocol = Self.initialAuthProposal(
            mode: configuration.authMode,
            policy: configuration.authPolicy
        )
    }

    /// Determine the initial LCP Authentication-Protocol option to propose based on
    /// `PPPAuthMode` and `ARAPAuthPolicy`.
    private static func initialAuthProposal(
        mode: PPPAuthMode,
        policy: ARAPAuthPolicy
    ) -> LCPAuthProtocol? {
        switch mode {
        case .none:
            // "No authentication" makes every caller a guest, so it needs guest access.
            return policy.allowGuest ? nil : .chapMD5
        case .pap:
            return .pap
        case .chap:
            return .chapMD5
        case .auto:
            // With guests only, skip LCP auth so Classic Macs with blank credentials connect
            // immediately. Once accounts exist, propose CHAP-MD5 first and fall back to PAP if
            // the peer Naks/Rejects CHAP; a peer that rejects both is a guest, if allowed.
            return policy.allowGuest && policy.users.isEmpty ? nil : .chapMD5
        }
    }

    /// Current immutable client snapshot for CLI, Platinum GUI, and MCP.
    public func snapshot() -> ARAPClientSnapshot {
        ARAPClientSnapshot(
            id: id,
            transportDescription: stream.deviceDescription,
            phase: phase,
            username: username,
            isGuest: isGuest,
            arapVersion: nil,
            assignedAddress: nil,
            connectSpeed: connectSpeed,
            connectedAt: connectedAt,
            rxPackets: rxPackets,
            txPackets: txPackets,
            rxBytes: rxBytes,
            txBytes: txBytes,
            dialInProtocol: .ppp,
            assignedIPv4: assignedIP,
            authMethod: authMethod
        )
    }

    private var isStarting = false

    /// Open the stream and begin Hayes AT / PPP LCP negotiation.
    public func start() async throws {
        guard readTask == nil, !isStarting, !isStopped else { return }
        isStarting = true
        defer { isStarting = false }

        try await stream.open()
        guard !isStopped else {
            await stream.close()
            return
        }
        let initBytes = modem.initialOutboundBytes()
        if !initBytes.isEmpty {
            try await stream.write(initBytes)
        }
        guard !isStopped else {
            await stream.close()
            return
        }

        if configuration.modemMode == .directRawMNP4, connectSpeed == nil {
            connectSpeed = configuration.baudRate
        }
        phase = .awaitingCarrier
        publishSnapshot()

        let incoming = await stream.incomingBytes()
        guard !isStopped else {
            await stream.close()
            return
        }
        readTask = Task { [weak self] in
            for await chunk in incoming {
                guard let self, !Task.isCancelled else { break }
                await self.handleIncomingBytes(chunk)
            }
            if let self {
                await self.stop(sendTerminate: false)
            }
        }

        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { break }
                await self.handleTimerTick()
            }
        }
    }

    /// Suspend until this PPP session closes.
    public func waitForCompletion() async {
        if isStopped { return }
        await withCheckedContinuation { cont in
            if isStopped {
                cont.resume()
            } else {
                completionWaiters.append(cont)
            }
        }
    }

    /// Cleanly terminate this PPP session, optionally transmitting an LCP `Terminate-Request`
    /// (RFC 1661 §5.5), releasing the IPv4 lease, and closing the stream.
    public func stop(sendTerminate: Bool = true, reason: String = "Server closing link") async {
        guard !isStopped else { return }
        isStopped = true

        timerTask?.cancel()
        timerTask = nil
        readTask?.cancel()
        readTask = nil

        var finalFrame = Data()
        if sendTerminate && (phase == .lcpNegotiation || phase == .authenticating || phase == .ipcpNegotiation || phase == .active) {
            let termID = allocateLCPID()
            let term = PPPControlPacket(
                code: .terminateRequest,
                identifier: termID,
                data: Data(reason.utf8)
            )
            finalFrame = framer.encodeFrame(protocolID: PPPProtocol.lcp, information: term.encode())
        }

        if let bridge = networkBridge {
            await bridge.releaseIPv4(sessionID: id)
        }
        assignedIP = nil
        assignment = nil

        await stream.close(afterWriting: finalFrame)
        phase = .disconnected
        publishSnapshot()
        onEnded?(id)

        let waiters = completionWaiters
        completionWaiters.removeAll()
        for w in waiters {
            w.resume()
        }
    }

    /// Deliver an outbound IPv4 packet (Host -> Classic Mac) over PPP protocol `0x0021`.
    public func sendOutboundIPv4(_ packetData: Data) async {
        guard !isStopped, phase == .active, ipcpOpened, !packetData.isEmpty else { return }
        txPackets &+= 1
        txBytes &+= UInt64(packetData.count)
        publishTraffic()
        pppLogger.debug("PPP TX IPv4 (\(packetData.count) B, txPackets=\(txPackets))")
        guard packetData.count > Int(peerMRU), let packet = IPv4Packet.parse(packetData, validateChecksum: false) else {
            await sendFrame(protocolID: PPPProtocol.ipv4, information: packetData)
            return
        }
        // The client may drop frames longer than the MRU it asked for (RFC 1661 §6.1).
        for fragment in packet.fragment(mtu: Int(peerMRU)) {
            await sendFrame(protocolID: PPPProtocol.ipv4, information: fragment)
        }
    }

    // MARK: - Incoming Byte & Frame Dispatch

    private func handleIncomingBytes(_ data: Data) async {
        guard !isStopped, !data.isEmpty else { return }

        if modem.state != .onlineData {
            let step = modem.feed(data)
            if !step.bytesToSend.isEmpty {
                try? await stream.write(step.bytesToSend)
            }
            if step.carrierLost {
                await stop(sendTerminate: false)
                return
            }
            if step.enteredDataMode {
                connectSpeed = step.connectSpeed ?? configuration.baudRate
                phase = .lcpNegotiation
                publishSnapshot()
                // Proactively send our initial LCP Configure-Request (RFC 1661 §4.1).
                await sendLCPConfigureRequest()
            }
            if !step.trailingDataBytes.isEmpty {
                await feedPPPBytes(step.trailingDataBytes)
            }
            return
        }

        // Without modem commands, a call begins with the first bytes. Requests sent before would run out of retries
        // while nobody is calling.
        if phase == .awaitingCarrier {
            phase = .lcpNegotiation
            publishSnapshot()
            await sendLCPConfigureRequest()
        }
        await feedPPPBytes(data)
    }

    private func feedPPPBytes(_ data: Data) async {
        let beforeBad = framer.badFCSCount
        let frames = framer.feed(data)
        if framer.badFCSCount > beforeBad {
            pppLogger.debug("PPP dropped \(framer.badFCSCount - beforeBad) frame(s) with bad FCS (total badFCS=\(framer.badFCSCount))")
        }
        if !frames.isEmpty {
            // Any valid frame shows that the caller is still there, not only an Echo-Reply.
            lastKeepaliveAt = Date()
            unansweredEchoes = 0
        }
        for frame in frames {
            guard !isStopped else { break }
            await dispatchFrame(frame)
        }
    }

    private func dispatchFrame(_ frame: PPPFrame) async {
        switch frame.protocolID {
        case PPPProtocol.lcp:
            await handleLCP(frame.information)

        case PPPProtocol.pap:
            guard lcpOpened else { return }
            await handlePAP(frame.information)

        case PPPProtocol.chap:
            guard lcpOpened else { return }
            await handleCHAP(frame.information)

        case PPPProtocol.ipcp:
            guard lcpOpened, authCompleted else { return }
            await handleIPCP(frame.information)

        case PPPProtocol.ipv4:
            guard lcpOpened, authCompleted, ipcpOpened else { return }
            await handleInboundIPv4(frame.information)

        default:
            // RFC 1661 §5.8: Reject unsupported protocols (such as CCP 0x80FD, ATCP 0x8029,
            // or IPv6CP 0x8057) via LCP Protocol-Reject so Classic Mac PPP clients move on
            // immediately without stalling for retries.
            if lcpOpened {
                let rejID = allocateLCPID()
                let rej = PPPControlPacket.protocolReject(
                    identifier: rejID,
                    rejectedProtocol: frame.protocolID,
                    rejectedInformation: frame.information
                )
                await sendFrame(protocolID: PPPProtocol.lcp, information: rej.encode())
            }
        }
    }

    // MARK: - RFC 1661 LCP State Machine

    private func allocateLCPID() -> UInt8 {
        let current = nextLCPID
        nextLCPID &+= 1
        if nextLCPID == 0 { nextLCPID = 1 }
        return current
    }

    private func buildLocalLCPOptions() -> [PPPConfigOption] {
        var opts: [PPPConfigOption] = []
        if proposeMRU {
            opts.append(LCPOptionCodec.mru(configuration.mru))
        }
        if proposeACCM {
            opts.append(LCPOptionCodec.accm(proposedACCM))
        }
        if let auth = proposedAuthProtocol {
            opts.append(auth.toConfigOption())
        }
        if proposeMagic {
            opts.append(LCPOptionCodec.magicNumber(localMagicNumber))
        }
        if proposePFC {
            opts.append(LCPOptionCodec.pfc())
        }
        if proposeACFC {
            opts.append(LCPOptionCodec.acfc())
        }
        return opts
    }

    private func sendLCPConfigureRequest() async {
        let reqID = allocateLCPID()
        lastLCPReqID = reqID
        lcpReqSentAt = Date()
        let opts = buildLocalLCPOptions()
        let pkt = PPPControlPacket(
            code: .configureRequest,
            identifier: reqID,
            data: PPPConfigOption.encodeList(opts)
        )
        await sendFrame(protocolID: PPPProtocol.lcp, information: pkt.encode())
    }

    private func handleLCP(_ info: Data) async {
        guard let pkt = PPPControlPacket.decode(info) else { return }
        guard let code = pkt.code else {
            // RFC 1661 §5.7: Unknown LCP code -> Code-Reject.
            let rej = PPPControlPacket(code: .codeReject, identifier: allocateLCPID(), data: info)
            await sendFrame(protocolID: PPPProtocol.lcp, information: rej.encode())
            return
        }

        switch code {
        case .configureRequest:
            await handleLCPConfigureRequest(pkt)

        case .configureAck:
            guard pkt.identifier == lastLCPReqID else { return }
            lcpSelfAcked = true
            lcpReqSentAt = nil
            await checkLCPOpened()

        case .configureNak:
            guard pkt.identifier == lastLCPReqID else { return }
            if let nakOpts = PPPConfigOption.decodeList(pkt.data) {
                for opt in nakOpts {
                    switch LCPOptionType(rawValue: opt.type) {
                    case .mru:
                        if let suggested = LCPOptionCodec.decodeUInt16(opt.value),
                           suggested >= PPPConstants.minimumMRU,
                           suggested <= PPPConstants.defaultMRU {
                            proposeMRU = (suggested != PPPConstants.defaultMRU)
                        }
                    case .accm:
                        // The peer needs these characters escaped, so that joins what this side needs
                        // (RFC 1662 section 7.1). The framer takes escaped characters in any case.
                        if let needed = LCPOptionCodec.decodeUInt32(opt.value) {
                            proposedACCM |= needed
                            // From now on such a character that arrives by itself came from the line (section 4.2).
                            framer.rxACCM = proposedACCM
                        }
                    case .magicNumber:
                        // Loopback or duplicate magic number: pick a fresh non-zero random magic.
                        localMagicNumber = UInt32.random(in: 1...UInt32.max)
                    case .authenticationProtocol:
                        // RFC 1661 §6.2: If we are in `.auto` mode and proposed CHAP-MD5,
                        // gracefully fall back to PAP when the peer Naks with PAP.
                        if configuration.authMode == .auto,
                           let suggestedAuth = LCPAuthProtocol.decode(value: opt.value),
                           suggestedAuth == .pap {
                            proposedAuthProtocol = .pap
                        }
                    default:
                        break
                    }
                }
            }
            lcpReqRetries += 1
            if lcpReqRetries > PPPConstants.maxConfigureRetries {
                await stop(sendTerminate: true, reason: "LCP negotiation retry limit exceeded")
                return
            }
            await sendLCPConfigureRequest()

        case .configureReject:
            guard pkt.identifier == lastLCPReqID else { return }
            if let rejOpts = PPPConfigOption.decodeList(pkt.data) {
                for opt in rejOpts {
                    switch LCPOptionType(rawValue: opt.type) {
                    case .mru:
                        proposeMRU = false
                    case .accm:
                        proposeACCM = false
                    case .magicNumber:
                        proposeMagic = false
                    case .protocolFieldCompression:
                        proposePFC = false
                    case .addressControlFieldCompression:
                        proposeACFC = false
                    case .authenticationProtocol:
                        if configuration.authMode == .auto && proposedAuthProtocol == .chapMD5 {
                            // Legacy peer rejected CHAP-MD5; fall back to PAP.
                            proposedAuthProtocol = .pap
                        } else if configuration.authMode == .auto && configuration.authPolicy.allowGuest {
                            // Peer has no credentials at all: continue as Guest.
                            proposedAuthProtocol = nil
                        } else if proposedAuthProtocol != nil {
                            // Peer refused mandatory authentication.
                            pppLogger.warning("PPP peer rejected mandatory authentication protocol")
                            await stop(sendTerminate: true, reason: "Authentication required")
                            return
                        }
                    default:
                        break
                    }
                }
            }
            lcpReqRetries += 1
            if lcpReqRetries > PPPConstants.maxConfigureRetries {
                await stop(sendTerminate: true, reason: "LCP negotiation retry limit exceeded")
                return
            }
            await sendLCPConfigureRequest()

        case .terminateRequest:
            // RFC 1661 §5.5–§5.6: Acknowledge Terminate-Request and close cleanly.
            let ack = PPPControlPacket(code: .terminateAck, identifier: pkt.identifier)
            await sendFrame(protocolID: PPPProtocol.lcp, information: ack.encode())
            await stop(sendTerminate: false)

        case .terminateAck:
            await stop(sendTerminate: false)

        case .echoRequest:
            // RFC 1661 §5.8: Reply with our Magic-Number + echoed payload bytes after the 4B peer magic.
            guard lcpOpened else { return }
            let echoPayload = pkt.data.count > 4 ? Data(pkt.data.dropFirst(4)) : Data()
            let reply = PPPControlPacket.echo(
                isReply: true,
                identifier: pkt.identifier,
                magicNumber: proposeMagic ? localMagicNumber : 0,
                payload: echoPayload
            )
            await sendFrame(protocolID: PPPProtocol.lcp, information: reply.encode())

        case .echoReply, .discardRequest, .protocolReject, .codeReject:
            break
        }
    }

    private func handleLCPConfigureRequest(_ pkt: PPPControlPacket) async {
        // If peer renegotiates LCP after link was opened, reset upper layers per RFC 1661 §4.1.
        if lcpOpened {
            lcpOpened = false
            lcpSelfAcked = false
            lcpPeerAcked = false
            authCompleted = false
            ipcpOpened = false
            ipcpSelfAcked = false
            ipcpPeerAcked = false
            framer.resetToDefaults()
            phase = .lcpNegotiation
            await sendLCPConfigureRequest()
        }

        guard let options = PPPConfigOption.decodeList(pkt.data) else {
            return
        }

        var nakOptions: [PPPConfigOption] = []
        var rejectOptions: [PPPConfigOption] = []

        var candidateMRU: UInt16 = PPPConstants.defaultMRU
        var candidateACCM: UInt32 = PPPConstants.defaultACCM
        var candidateMagic: UInt32 = 0
        var candidatePFC = false
        var candidateACFC = false

        for opt in options {
            guard let optType = LCPOptionType(rawValue: opt.type) else {
                rejectOptions.append(opt)
                continue
            }
            switch optType {
            case .mru:
                guard let mru = LCPOptionCodec.decodeUInt16(opt.value) else {
                    rejectOptions.append(opt)
                    continue
                }
                if mru < PPPConstants.minimumMRU {
                    nakOptions.append(LCPOptionCodec.mru(PPPConstants.minimumMRU))
                } else {
                    candidateMRU = mru
                }

            case .accm:
                guard let accm = LCPOptionCodec.decodeUInt32(opt.value) else {
                    rejectOptions.append(opt)
                    continue
                }
                candidateACCM = accm

            case .authenticationProtocol:
                // Dial-in client should not require server authentication.
                rejectOptions.append(opt)

            case .magicNumber:
                guard let magic = LCPOptionCodec.decodeUInt32(opt.value) else {
                    rejectOptions.append(opt)
                    continue
                }
                if magic == 0 || (proposeMagic && magic == localMagicNumber) {
                    // RFC 1661 §6.4: Non-zero distinct magic number required.
                    var suggested = UInt32.random(in: 1...UInt32.max)
                    if suggested == localMagicNumber { suggested &+= 1 }
                    nakOptions.append(LCPOptionCodec.magicNumber(suggested))
                } else {
                    candidateMagic = magic
                }

            case .protocolFieldCompression:
                guard opt.value.isEmpty else {
                    rejectOptions.append(opt)
                    continue
                }
                candidatePFC = true

            case .addressControlFieldCompression:
                guard opt.value.isEmpty else {
                    rejectOptions.append(opt)
                    continue
                }
                candidateACFC = true
            }
        }

        // RFC 1661 §§5.3–5.4: Configure-Reject takes precedence over Configure-Nak.
        if !rejectOptions.isEmpty {
            let rej = PPPControlPacket(
                code: .configureReject,
                identifier: pkt.identifier,
                data: PPPConfigOption.encodeList(rejectOptions)
            )
            await sendFrame(protocolID: PPPProtocol.lcp, information: rej.encode())
            return
        }

        if !nakOptions.isEmpty {
            let nak = PPPControlPacket(
                code: .configureNak,
                identifier: pkt.identifier,
                data: PPPConfigOption.encodeList(nakOptions)
            )
            await sendFrame(protocolID: PPPProtocol.lcp, information: nak.encode())
            return
        }

        // All peer options acceptable -> send Configure-Ack echoing the exact option bytes.
        peerMRU = candidateMRU
        peerACCM = candidateACCM
        peerMagicNumber = candidateMagic
        peerRequestedPFC = candidatePFC
        peerRequestedACFC = candidateACFC
        lcpPeerAcked = true

        let ack = PPPControlPacket(
            code: .configureAck,
            identifier: pkt.identifier,
            data: pkt.data
        )
        await sendFrame(protocolID: PPPProtocol.lcp, information: ack.encode())
        await checkLCPOpened()
    }

    private func checkLCPOpened() async {
        guard !lcpOpened, lcpSelfAcked, lcpPeerAcked else { return }
        lcpOpened = true

        // Apply negotiated RFC 1662 / RFC 1661 framing options now that LCP is Opened.
        framer.txACCM = peerACCM
        // A peer that refuses the option escapes them all.
        framer.rxACCM = proposeACCM ? proposedACCM : PPPConstants.defaultACCM
        framer.txProtocolCompression = peerRequestedPFC
        framer.txAddressControlCompression = peerRequestedACFC

        if let auth = proposedAuthProtocol {
            phase = .authenticating
            publishSnapshot()
            switch auth {
            case .chapMD5:
                authMethod = "CHAP-MD5"
                await sendCHAPChallenge()
            case .pap:
                authMethod = "PAP"
                // PAP is client-initiated (peer sends Authenticate-Request).
            case .other:
                await stop(sendTerminate: true, reason: "Unsupported auth protocol")
            }
        } else {
            authCompleted = true
            isGuest = true
            username = "Guest"
            authMethod = "Guest"
            await beginIPCP()
        }
    }

    // MARK: - PAP (RFC 1334) & CHAP-MD5 (RFC 1994) Authentication

    private func handlePAP(_ info: Data) async {
        guard proposedAuthProtocol == .pap, lcpOpened, let pkt = PAPPacket.decode(info),
              case .authenticateRequest(let reqID, let peerID, let password) = pkt else {
            return
        }
        guard !authCompleted else {
            // The answer may have been lost. RFC 1334 §2.2.1: requests received after the
            // authentication phase MUST get the same reply code, and change nothing.
            await sendPAPAck(identifier: reqID)
            return
        }

        let trimmedUser = peerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLockedOut = loginThrottle.isLockedOut(stream.callerKey)
        let authenticated: Bool
        if let account = configuration.authPolicy.account(forUsername: trimmedUser),
           constantTimeEqual(account.password.precomposedStringWithCanonicalMapping.utf8,
                             password.precomposedStringWithCanonicalMapping.utf8),
           !isLockedOut {
            username = account.username
            isGuest = false
            authenticated = true
        } else if configuration.authPolicy.allowGuest && (trimmedUser.isEmpty || trimmedUser.caseInsensitiveCompare("guest") == .orderedSame) {
            username = "Guest"
            isGuest = true
            authenticated = true
        } else {
            authenticated = false
        }

        if authenticated {
            authCompleted = true
            authMethod = "PAP"
            await sendPAPAck(identifier: reqID)
            await beginIPCP()
        } else {
            loginThrottle.failed(stream.callerKey)
            let nak = PAPPacket.authenticateNak(
                identifier: reqID,
                message: "Invalid username or password."
            )
            await sendFrame(protocolID: PPPProtocol.pap, information: nak.encode())
            await stop(sendTerminate: true, reason: "PAP authentication failed")
        }
    }

    private func sendPAPAck(identifier: UInt8) async {
        let ack = PAPPacket.authenticateAck(identifier: identifier, message: "Welcome to \(configuration.serverName)")
        await sendFrame(protocolID: PPPProtocol.pap, information: ack.encode())
    }

    private func sendCHAPSuccess(identifier: UInt8) async {
        let success = CHAPPacket.success(identifier: identifier, message: "Welcome to \(configuration.serverName)")
        await sendFrame(protocolID: PPPProtocol.chap, information: success.encode())
    }

    private func sendCHAPChallenge() async {
        var challengeBytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<challengeBytes.count {
            challengeBytes[i] = UInt8.random(in: 0...255)
        }
        chapChallengeValue = Data(challengeBytes)
        chapSentAt = Date()
        let pkt = CHAPPacket.challenge(
            identifier: chapChallengeID,
            value: chapChallengeValue,
            name: configuration.serverName
        )
        await sendFrame(protocolID: PPPProtocol.chap, information: pkt.encode())
    }

    private func handleCHAP(_ info: Data) async {
        guard proposedAuthProtocol == .chapMD5, lcpOpened, let pkt = CHAPPacket.decode(info),
              case .response(let respID, let respValue, let name) = pkt else {
            return
        }
        guard respID == chapChallengeID else { return }
        guard !authCompleted else {
            // The answer may have been lost. RFC 1994 §4.1: a repeated Response to the current
            // Challenge MUST get the same reply code, and changes nothing.
            await sendCHAPSuccess(identifier: respID)
            return
        }
        chapSentAt = nil

        let trimmedUser = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Same guest names as PAP. An account named "Guest" still needs its password.
        let account = configuration.authPolicy.account(forUsername: trimmedUser)
        let isGuestLogin = account == nil && configuration.authPolicy.allowGuest
            && (trimmedUser.isEmpty || trimmedUser.caseInsensitiveCompare("guest") == .orderedSame)
        // Checked for an unknown name as well, so that the time it takes says nothing.
        let matches = CHAPMD5.verify(
            response: respValue,
            identifier: chapChallengeID,
            secret: account?.password ?? "",
            challenge: chapChallengeValue
        )
        if isGuestLogin || (account != nil && matches && !loginThrottle.isLockedOut(stream.callerKey)) {
            username = account?.username ?? "Guest"
            isGuest = isGuestLogin
            authCompleted = true
            authMethod = "CHAP-MD5"
            await sendCHAPSuccess(identifier: respID)
            await beginIPCP()
        } else {
            loginThrottle.failed(stream.callerKey)
            let failure = CHAPPacket.failure(
                identifier: respID,
                message: "Authentication failed."
            )
            await sendFrame(protocolID: PPPProtocol.chap, information: failure.encode())
            await stop(sendTerminate: true, reason: "CHAP authentication failed")
        }
    }

    // MARK: - RFC 1332 / RFC 1877 IPCP State Machine

    private func allocateIPCPID() -> UInt8 {
        let current = nextIPCPID
        nextIPCPID &+= 1
        if nextIPCPID == 0 { nextIPCPID = 1 }
        return current
    }

    private func ensureIPAssignment(requestedIP: IPv4Address? = nil) async -> PPPIPAssignment? {
        if let assignment {
            // The address was picked when IPCP began. The caller may ask for another one of the pool until
            // the connection is open (RFC 1332 section 3.3).
            guard let requestedIP, !requestedIP.isZero, requestedIP != assignment.clientIP, !ipcpOpened else {
                return assignment
            }
        }
        guard let bridge = networkBridge else { return assignment }
        let allocated = await bridge.allocateIPv4(
            sessionID: id,
            requestedIP: requestedIP,
            deliverOutboundIPv4: { [weak self] packetData in
                await self?.sendOutboundIPv4(packetData)
            }
        )
        if let allocated {
            self.assignment = allocated
            self.assignedIP = allocated.clientIP
        }
        return allocated ?? assignment
    }

    private func beginIPCP() async {
        phase = .ipcpNegotiation
        publishSnapshot()

        guard await ensureIPAssignment() != nil else {
            pppLogger.warning("PPP IPCP failed: no IPv4 addresses available in pool")
            await stop(sendTerminate: true, reason: "IPv4 address pool exhausted")
            return
        }
        await sendIPCPConfigureRequest()
    }

    private func sendIPCPConfigureRequest() async {
        guard let assignment else { return }
        let reqID = allocateIPCPID()
        lastIPCPReqID = reqID
        ipcpReqSentAt = Date()

        var opts: [PPPConfigOption] = []
        if proposeGatewayIP {
            opts.append(IPCPOptionCodec.ipAddress(assignment.gatewayIP))
        }
        let pkt = PPPControlPacket(
            code: .configureRequest,
            identifier: reqID,
            data: PPPConfigOption.encodeList(opts)
        )
        await sendFrame(protocolID: PPPProtocol.ipcp, information: pkt.encode())
    }

    private func handleIPCP(_ info: Data) async {
        guard let pkt = PPPControlPacket.decode(info), let code = pkt.code else { return }

        switch code {
        case .configureRequest:
            await handleIPCPConfigureRequest(pkt)

        case .configureAck:
            guard pkt.identifier == lastIPCPReqID else { return }
            ipcpSelfAcked = true
            ipcpReqSentAt = nil
            await checkIPCPOpened()

        case .configureNak:
            guard pkt.identifier == lastIPCPReqID else { return }
            // Server keeps its gateway IP unless rejected; re-send with incremented ID.
            ipcpReqRetries += 1
            if ipcpReqRetries > PPPConstants.maxConfigureRetries {
                await stop(sendTerminate: true, reason: "IPCP negotiation retry limit exceeded")
                return
            }
            await sendIPCPConfigureRequest()

        case .configureReject:
            guard pkt.identifier == lastIPCPReqID else { return }
            if let rejOpts = PPPConfigOption.decodeList(pkt.data) {
                for opt in rejOpts where opt.type == IPCPOptionType.ipAddress.rawValue {
                    proposeGatewayIP = false
                }
            }
            ipcpReqRetries += 1
            if ipcpReqRetries > PPPConstants.maxConfigureRetries {
                await stop(sendTerminate: true, reason: "IPCP negotiation retry limit exceeded")
                return
            }
            await sendIPCPConfigureRequest()

        case .terminateRequest:
            let ack = PPPControlPacket(code: .terminateAck, identifier: pkt.identifier)
            await sendFrame(protocolID: PPPProtocol.ipcp, information: ack.encode())
            resetIPCP()

        case .terminateAck, .codeReject:
            break

        default:
            break
        }
    }

    /// Forgets what was agreed, because the caller closed IPCP or negotiates it again during the call.
    private func resetIPCP() {
        ipcpOpened = false
        ipcpSelfAcked = false
        ipcpPeerAcked = false
        ipcpReqSentAt = nil
        ipcpReqRetries = 0
    }

    private func handleIPCPConfigureRequest(_ pkt: PPPControlPacket) async {
        guard let options = PPPConfigOption.decodeList(pkt.data) else { return }
        // IPCP was open, or the caller closed it and now opens it again, also in the middle of the negotiation. Both
        // sides then need a new request and answer (RFC 1661 section 4.1).
        let isClosed = phase == .ipcpNegotiation && !ipcpSelfAcked && ipcpReqSentAt == nil
        if phase == .active || isClosed {
            resetIPCP()
            phase = .ipcpNegotiation
            publishSnapshot()
            await sendIPCPConfigureRequest()
        }

        // Extract peer's requested IPv4 address (if any) before allocating from the pool.
        let requestedIP: IPv4Address? = options.first(where: {
            $0.type == IPCPOptionType.ipAddress.rawValue
        }).flatMap { IPCPOptionCodec.decodeIPv4($0.value) }

        guard let assignment = await ensureIPAssignment(requestedIP: requestedIP) else {
            await stop(sendTerminate: true, reason: "IPv4 address pool exhausted")
            return
        }

        var nakOptions: [PPPConfigOption] = []
        var rejectOptions: [PPPConfigOption] = []

        for opt in options {
            guard let optType = IPCPOptionType(rawValue: opt.type) else {
                rejectOptions.append(opt)
                continue
            }
            switch optType {
            case .ipCompressionProtocol:
                // Reject Van Jacobson TCP/IP header compression so Classic Macs send clean IPv4.
                rejectOptions.append(opt)

            case .ipAddress:
                guard let reqIP = IPCPOptionCodec.decodeIPv4(opt.value) else {
                    rejectOptions.append(opt)
                    continue
                }
                if reqIP != assignment.clientIP {
                    nakOptions.append(IPCPOptionCodec.ipAddress(assignment.clientIP))
                }

            case .primaryDNS:
                guard let reqDNS = IPCPOptionCodec.decodeIPv4(opt.value) else {
                    rejectOptions.append(opt)
                    continue
                }
                if reqDNS != assignment.primaryDNS {
                    nakOptions.append(IPCPOptionCodec.primaryDNS(assignment.primaryDNS))
                }

            case .secondaryDNS:
                guard let reqDNS = IPCPOptionCodec.decodeIPv4(opt.value) else {
                    rejectOptions.append(opt)
                    continue
                }
                if let secDNS = assignment.secondaryDNS {
                    if reqDNS != secDNS {
                        nakOptions.append(IPCPOptionCodec.secondaryDNS(secDNS))
                    }
                } else {
                    rejectOptions.append(opt)
                }

            case .primaryNBNS, .secondaryNBNS:
                rejectOptions.append(opt)
            }
        }

        if !rejectOptions.isEmpty {
            let rej = PPPControlPacket(
                code: .configureReject,
                identifier: pkt.identifier,
                data: PPPConfigOption.encodeList(rejectOptions)
            )
            await sendFrame(protocolID: PPPProtocol.ipcp, information: rej.encode())
            return
        }

        if !nakOptions.isEmpty {
            let nak = PPPControlPacket(
                code: .configureNak,
                identifier: pkt.identifier,
                data: PPPConfigOption.encodeList(nakOptions)
            )
            await sendFrame(protocolID: PPPProtocol.ipcp, information: nak.encode())
            return
        }

        ipcpPeerAcked = true
        let ack = PPPControlPacket(
            code: .configureAck,
            identifier: pkt.identifier,
            data: pkt.data
        )
        await sendFrame(protocolID: PPPProtocol.ipcp, information: ack.encode())
        await checkIPCPOpened()
    }

    private func checkIPCPOpened() async {
        guard !ipcpOpened, ipcpSelfAcked, ipcpPeerAcked else { return }
        ipcpOpened = true
        phase = .active
        // Not again when a client negotiates anew during the call, or that would extend its time.
        if !hasBeenActive {
            hasBeenActive = true
            connectedAt = Date()
        }
        pppLogger.info(
            "PPP session \(id.prefix(8)) active: user=\(username) auth=\(authMethod ?? "none") ip=\(assignedIP?.description ?? "?")"
        )
        publishSnapshot()
    }

    // MARK: - Active IPv4 Forwarding (`0x0021`)

    private func handleInboundIPv4(_ data: Data) async {
        guard !data.isEmpty else { return }
        rxPackets &+= 1
        rxBytes &+= UInt64(data.count)
        publishTraffic()
        pppLogger.debug("PPP RX IPv4 (\(data.count) B, rxPackets=\(rxPackets))")
        if let bridge = networkBridge {
            await bridge.forwardInboundIPv4(data, fromSessionID: id)
        }
    }

    // MARK: - Restart Timers (RFC 1661 §4.6)

    private func handleTimerTick() async {
        guard !isStopped else { return }
        if hasUnpublishedTraffic { publishTraffic() }
        let now = Date()
        let interval = TimeInterval(configuration.restartTimerMilliseconds) / 1000.0

        let timeLimit = configuration.maxConnectTimeSeconds
        if phase == .active, timeLimit > 0, now.timeIntervalSince(connectedAt) >= TimeInterval(timeLimit) {
            await stop(sendTerminate: true, reason: "Connection time limit reached")
            return
        }

        if phase == .lcpNegotiation, !lcpSelfAcked, let sent = lcpReqSentAt,
           now.timeIntervalSince(sent) >= interval {
            lcpReqRetries += 1
            if lcpReqRetries > PPPConstants.maxConfigureRetries {
                await stop(sendTerminate: true, reason: "LCP timeout")
                return
            }
            await sendLCPConfigureRequest()
            return
        }

        if phase == .authenticating, proposedAuthProtocol == .chapMD5, !authCompleted,
           let sent = chapSentAt, now.timeIntervalSince(sent) >= interval {
            chapRetries += 1
            if chapRetries > 5 {
                await stop(sendTerminate: true, reason: "CHAP challenge timeout")
                return
            }
            chapChallengeID &+= 1
            await sendCHAPChallenge()
            return
        }

        if phase == .ipcpNegotiation, !ipcpSelfAcked, let sent = ipcpReqSentAt,
           now.timeIntervalSince(sent) >= interval {
            ipcpReqRetries += 1
            if ipcpReqRetries > PPPConstants.maxConfigureRetries {
                await stop(sendTerminate: true, reason: "IPCP timeout")
                return
            }
            await sendIPCPConfigureRequest()
            return
        }

        // RFC 1661 §5.8: probe a silent peer. A serial line reports no hangup here (it is opened
        // with CLOCAL), so without this a caller that dropped would hold the line forever.
        let echoInterval = TimeInterval(configuration.echoIntervalMilliseconds) / 1000.0
        if phase == .active, echoInterval > 0, now.timeIntervalSince(lastKeepaliveAt) >= echoInterval {
            guard unansweredEchoes < Self.maxUnansweredEchoes else {
                await stop(sendTerminate: true, reason: "No reply from peer")
                return
            }
            unansweredEchoes += 1
            lastKeepaliveAt = now
            let echo = PPPControlPacket.echo(
                isReply: false,
                identifier: allocateLCPID(),
                magicNumber: proposeMagic ? localMagicNumber : 0,
                payload: Data()
            )
            await sendFrame(protocolID: PPPProtocol.lcp, information: echo.encode())
        }
    }

    // MARK: - Helpers

    private func sendFrame(protocolID: UInt16, information: Data) async {
        let wire = framer.encodeFrame(protocolID: protocolID, information: information)
        do {
            try await stream.write(wire)
        } catch {
            pppLogger.debug("PPP write failed on \(id.prefix(8)): \(error)")
        }
    }

    private func publishSnapshot() {
        lastPublishedAt = .now
        hasUnpublishedTraffic = false
        onUpdate?(snapshot())
    }

    /// Publishes the counters at most once a second. What comes in between waits for the timer.
    private func publishTraffic() {
        hasUnpublishedTraffic = true
        if let lastPublishedAt, ContinuousClock.now - lastPublishedAt < .seconds(1) { return }
        publishSnapshot()
    }
}
