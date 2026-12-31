// TimeLordServer.swift
// TimeServer
//
// AppleTalk ATP TimeLord server (`<name>:TimeLord@<zone>`) compatible with
// Classic Mac System 6–8.1 Tardis / TimeLord CDEVs and Apple IIgs DaveX clients,
// plus a lightweight TimeLord ATP client for CLI queries and automated testing.
//
// Specification references:
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (NBP, pp. 7-1 to 7-17)
// - Inside AppleTalk, Second Edition (1990), Chapter 8: Zone Information Protocol (ZIP, pp. 8-1 to 8-24)
// - Inside AppleTalk, Second Edition (1990), Chapter 9: AppleTalk Transaction Protocol (ATP, pp. 9-1 to 9-28;
//   ALO pp. 9-5 to 9-6; XO RspCB caching & TRel release timer pp. 9-6 to 9-8, 9-15, 9-21 to 9-25)
// - University of Melbourne `Timelord 1.4` (`DRVR 45 .UMELTmld`: `process @ 0x045e`, local `Time`
//   `0x020C` @ `0x04b0`), `tardis 1.6` (`NETW 128 .UMELTrds`: raw `_SetDateTime` `0xA03A` @ `0x02aa`,
//   context `0/1/2` @ `0x0268`), and Netatalk `etc/timelord/timelord.c`
//   (`docs/reverse-engineering/02-timelord-interpoll-macip.md` §2)

public import Foundation
public import AppleTalkCore
import Logging

private let timeLordLogger = Logger(label: "com.codebutler.aftertalk.timelord")

// MARK: - Configuration, Records, Events & Snapshot

/// Runtime configuration for ``TimeLordServer``.
///
/// Controls the NBP entity identity (`<serverName>:TimeLord@<zone>`), GMT vs. local epoch mode
/// (``TimeLordTimeZoneMode``), and optional explicit DDP socket binding.
public struct TimeLordServerConfiguration: Sendable, Equatable {
    /// NBP Object name (fitted to the 32-byte NBP field limit per *Inside AppleTalk*, Ch. 7 p. 7-17).
    public var serverName: String
    /// NBP Zone name (`"*"` registers in the node's default/local zone per Ch. 7 p. 7-17).
    public var zone: String
    /// Whether served Mac epoch timestamps use local wall-clock time (`.local`, authentic default)
    /// or UTC (`.gmt`, opt-in).
    ///
    /// Verified against `Timelord 1.4` (`DRVR 45 @ 0x04b0`, serving low-memory local `Time` `0x020C`)
    /// and `tardis 1.6` (`NETW 128 @ 0x02a6..0x02aa`, passing the 4-byte server reply directly to
    /// `_SetDateTime` `0xA03A` without applying PRAM GMT offset via `_ReadLocation` `0xA0E4`).
    public var timeZoneMode: TimeLordTimeZoneMode
    /// Optional explicit DDP socket number. When `nil`, allocates a dynamic socket (DAS `128...254`,
    /// Ch. 4 p. 4-5) on `AppleTalkNode` or defaults to ``TimeLordConstants/defaultStandaloneSocket``
    /// (`204`) in standalone mode.
    public var socket: UInt8?

    /// Create a TimeLord server configuration (defaults to `.local` time to match `Timelord 1.4`
    /// `DRVR 45 @ 0x04b0` and `tardis 1.6` `NETW 128 @ 0x02aa`).
    public init(
        serverName: String = TimeLordServerConfiguration.defaultServerName(),
        zone: String = "*",
        timeZoneMode: TimeLordTimeZoneMode = .local,
        socket: UInt8? = nil
    ) {
        self.serverName = serverName
        self.zone = zone
        self.timeZoneMode = timeZoneMode
        self.socket = socket
    }

    /// Derive a default NBP-safe server name from the host's short hostname (falling back to `"AfterTalk"`).
    public static func defaultServerName() -> String {
        #if os(WASI)
        return "AfterTalk"
        #else
        let host = ProcessInfo.processInfo.hostName
            .split(separator: ".")
            .first
            .map(String.init) ?? ""
        let trimmed = trimWhitespace(host)
        if trimmed.isEmpty {
            return "AfterTalk"
        }
        return NBPNameMatcher.fitted(trimmed)
        #endif
    }
}

/// Audit record of a single TimeLord `TL_GETTIME` request served by ``TimeLordServer``.
public struct TimeLordSyncRecord: Sendable, Equatable, Identifiable {
    /// Monotonically increasing record ID for UI table identity.
    public let id: UInt64
    /// Server clock instant when the request was handled.
    public let timestamp: Date
    /// Requester AppleTalk address formatted as `"net.node.socket"`.
    public let clientAddress: String
    /// Optional MacRoman machine name supplied by Tardis clients.
    public let clientName: String?
    /// Optional Tardis context (`at boot`, `in chooser`, or `periodic`).
    public let context: TimeLordRequestContext?
    /// 32-bit unsigned Classic Mac epoch timestamp returned in `TL_OK`.
    public let servedMacTime: UInt32
    /// True if `TL_OK` was served; false for failed/invalid requests.
    public let succeeded: Bool

    /// Create a TimeLord sync record.
    public init(
        id: UInt64,
        timestamp: Date,
        clientAddress: String,
        clientName: String? = nil,
        context: TimeLordRequestContext? = nil,
        servedMacTime: UInt32,
        succeeded: Bool = true
    ) {
        self.id = id
        self.timestamp = timestamp
        self.clientAddress = clientAddress
        self.clientName = clientName
        self.context = context
        self.servedMacTime = servedMacTime
        self.succeeded = succeeded
    }
}

/// Asynchronous lifecycle and traffic events emitted by ``TimeLordServer``.
public enum TimeLordServerEvent: Sendable, Equatable {
    /// Server bound its AppleTalk socket and began answering TimeLord ATP requests.
    case started(address: AppleTalkAddress, interface: String)
    /// Server answered a `TL_GETTIME` request with `TL_OK`.
    case timeServed(TimeLordSyncRecord)
    /// Server rejected an unrecognized command code with `TL_BAD`.
    case invalidRequest(command: UInt32, client: AppleTalkAddress)
    /// Server stopped and released its AppleTalk socket.
    case stopped
}

/// Point-in-time status snapshot returned by ``TimeLordServer/snapshot()`` for CLI/GUI views.
public struct TimeLordServerSnapshot: Sendable, Equatable {
    /// Whether the server read loop is active.
    public let isRunning: Bool
    /// Configured NBP server object name.
    public let serverName: String
    /// Active AppleTalk interface label (or `"node"` when sharing an `AppleTalkNode`).
    public let interface: String
    /// Bound `(network, node, socket)` address while running, or `nil` when stopped.
    public let boundAddress: AppleTalkAddress?
    /// Active GMT vs. local epoch mode.
    public let timeZoneMode: TimeLordTimeZoneMode
    /// Total unique `TL_GETTIME` requests served (XO retransmissions do not increment this count).
    public let requestsServed: UInt64
    /// Total requests rejected with `TL_BAD`.
    public let invalidRequests: UInt64
    /// Most recent sync records (newest first, capped at 50 entries).
    public let recentSyncs: [TimeLordSyncRecord]
    /// Timestamp when the server was started, or `nil` when stopped.
    public let startedAt: Date?

    /// Create a server status snapshot.
    public init(
        isRunning: Bool,
        serverName: String,
        interface: String,
        boundAddress: AppleTalkAddress?,
        timeZoneMode: TimeLordTimeZoneMode,
        requestsServed: UInt64,
        invalidRequests: UInt64,
        recentSyncs: [TimeLordSyncRecord],
        startedAt: Date?
    ) {
        self.isRunning = isRunning
        self.serverName = serverName
        self.interface = interface
        self.boundAddress = boundAddress
        self.timeZoneMode = timeZoneMode
        self.requestsServed = requestsServed
        self.invalidRequests = invalidRequests
        self.recentSyncs = recentSyncs
        self.startedAt = startedAt
    }
}

// MARK: - TimeLord Server Actor

/// AppleTalk ATP TimeLord server supporting both a shared `AppleTalkNode` and
/// standalone `AppleTalkDatagramIO` (`LocalAppleTalkService`, `LToUDPService`,
/// `AURPTunnelService`, `XPCDDPDatagramIO`).
///
/// Implements both ATP transaction modes defined in *Inside AppleTalk, Second Edition*, Ch. 9:
/// - **At-Least-Once (ALO, `XO = 0`, pp. 9-5–9-6)**: answers every `TReq` directly with a fresh
///   `TResp` (`0x90`, `EOM = 1`, `seq = 0`).
/// - **Exactly-Once (XO, `XO = 1`, pp. 9-6–9-8, 9-15, 9-24–9-25)**: caches each `TResp` in an
///   in-memory RspCB table keyed by `(requesterAddress, TID)` for the client's requested `TRel`
///   release-timer duration (CI bits 2–0: 30 s to 8 min, defaulting to 30 s), replays the cached
///   `TResp` on duplicate `TReq` without double-counting, resets the release timer on replay, and
///   frees the entry immediately upon receiving a matching `TRel` (`0xC0`).
public actor TimeLordServer {
    private enum Mode {
        case node(AppleTalkNode)
        case standalone(io: any AppleTalkDatagramIO, interface: String, preferredAddress: AppleTalkAddress?, ownsIO: Bool)
    }

    /// ATP RspCB lookup key per *Inside AppleTalk*, Ch. 9 p. 9-24 (requester socket address + TID).
    private struct XOKey: Hashable {
        let requester: AppleTalkAddress
        let transactionID: UInt16
    }

    /// Cached ATP XO response buffer (RspCB) with its release-timer timestamp and negotiated TTL.
    private struct CachedXOReply {
        let payload: Data
        var lastActivityAt: Date
        let releaseTimeout: TimeInterval
    }

    private static let maxRecentSyncs = 50
    /// Most `RspCB` entries kept for exactly-once replies.
    private static let maxCachedReplies = 256

    /// Immutable server configuration provided at initialization.
    public let configuration: TimeLordServerConfiguration
    private let mode: Mode
    private let clock: @Sendable () -> Date
    private let timeZone: TimeZone
    private let onEvent: (@Sendable (TimeLordServerEvent) async -> Void)?

    private var serverIO: (any AppleTalkDatagramIO)?
    private var serverAddress: AppleTalkAddress?
    private var interfaceName: String = ""
    private var learnedLocalZone: String?
    private var isStandaloneMode = false
    private var isRunning = false
    private var startedAt: Date?

    private var readerTask: Task<Void, Never>?
    private var xoCache: [XOKey: CachedXOReply] = [:]

    private var nextSyncID: UInt64 = 1
    private var requestsServed: UInt64 = 0
    private var invalidRequests: UInt64 = 0
    private var recentSyncs: [TimeLordSyncRecord] = []

    /// Create a TimeLord server running on an existing shared `AppleTalkNode`
    /// (which handles address acquisition, NBP NIS registration, and socket multiplexing).
    public init(
        node: AppleTalkNode,
        configuration: TimeLordServerConfiguration = TimeLordServerConfiguration(),
        clock: (@Sendable () -> Date)? = nil,
        timeZone: TimeZone = .current,
        onEvent: (@Sendable (TimeLordServerEvent) async -> Void)? = nil
    ) {
        self.mode = .node(node)
        self.configuration = configuration
        self.clock = clock ?? { Date() }
        self.timeZone = timeZone
        self.onEvent = onEvent
    }

    /// Create a standalone TimeLord server running directly over any `AppleTalkDatagramIO`
    /// (handling its own address acquisition and NBP `LkUp`/`FwdReq` responses on socket 2).
    public init(
        io: any AppleTalkDatagramIO,
        interface: String,
        localAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true,
        configuration: TimeLordServerConfiguration = TimeLordServerConfiguration(),
        clock: (@Sendable () -> Date)? = nil,
        timeZone: TimeZone = .current,
        onEvent: (@Sendable (TimeLordServerEvent) async -> Void)? = nil
    ) {
        self.mode = .standalone(io: io, interface: interface, preferredAddress: localAddress, ownsIO: ownsIO)
        self.configuration = configuration
        self.interfaceName = interface
        self.clock = clock ?? { Date() }
        self.timeZone = timeZone
        self.onEvent = onEvent
    }

    /// Bound AppleTalk internet socket address while running, or `nil` when stopped.
    public var listeningAddress: AppleTalkAddress? { serverAddress }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start the TimeLord server, bind an ATP socket, register `<name>:TimeLord@<zone>`,
    /// and begin answering ATP time requests.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        guard !isRunning else {
            return serverAddress ?? AppleTalkAddress(
                network: 0,
                node: 0,
                socket: configuration.socket ?? TimeLordConstants.defaultStandaloneSocket
            )
        }
        guard !isStarting else { throw CancellationError() }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        let primaryName = NBPNameMatcher.fitted(configuration.serverName)

        switch mode {
        case .node(let node):
            isStandaloneMode = false
            let socket = try await node.openSocket(configuration.socket)
            guard lifecycleGeneration == gen else {
                await socket.close()
                throw CancellationError()
            }
            try socket.registerNBPName(
                object: primaryName,
                type: TimeLordConstants.nbpType,
                zone: configuration.zone
            )
            self.serverIO = socket
            self.serverAddress = socket.address
            self.interfaceName = "node"

        case .standalone(let io, let interface, let preferredAddress, let ownsIO):
            isStandaloneMode = true
            self.interfaceName = interface
            let bindSocket = configuration.socket ?? TimeLordConstants.defaultStandaloneSocket
            if ownsIO {
                try await io.open(interface: interface, promiscuous: true)
            }
            guard lifecycleGeneration == gen else {
                if ownsIO { await io.close() }
                throw CancellationError()
            }
            let acquired: AppleTalkAddress
            if let preferred = preferredAddress {
                try await io.setLocalAddress(network: preferred.network, node: preferred.node)
                acquired = preferred
            } else if let selfAddressing = io as? any AppleTalkSelfAddressingIO,
                      let assigned = await selfAddressing.acquiredLocalAddress(), assigned.network != 0 {
                // The transport already owns an address (LToUDP, TashTalk). Without a network
                // number it is not complete: the discovery below keeps it and asks a router.
                acquired = assigned
            } else {
                let (addr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: interface,
                    io: io,
                    replySocket: bindSocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )
                acquired = addr
                self.learnedLocalZone = discovery.myZone
            }
            guard lifecycleGeneration == gen else {
                if ownsIO { await io.close() }
                throw CancellationError()
            }
            self.serverIO = io
            self.serverAddress = AppleTalkAddress(
                network: acquired.network,
                node: acquired.node,
                socket: bindSocket
            )
        }

        isRunning = true
        startedAt = clock()

        readerTask = Task { [weak self] in
            guard let self else { return }
            await self.runReadLoop()
        }

        let bound = serverAddress!
        timeLordLogger.info(
            "TimeLordServer '\(primaryName):\(TimeLordConstants.nbpType)@\(configuration.zone)' listening on \(bound.network).\(bound.node).\(bound.socket) (mode: \(configuration.timeZoneMode.rawValue))"
        )
        await onEvent?(.started(address: bound, interface: interfaceName))
        return bound
    }

    /// Stop the TimeLord server, cancel its receive task, clear XO RspCB cache, and release the socket.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning || serverIO != nil else { return }
        isRunning = false

        readerTask?.cancel()
        readerTask = nil
        xoCache.removeAll()

        switch mode {
        case .node:
            await serverIO?.close()
        case .standalone(_, _, _, let ownsIO):
            if ownsIO {
                await serverIO?.close()
            }
        }

        serverIO = nil
        serverAddress = nil
        startedAt = nil

        await onEvent?(.stopped)
    }

    /// Return an actor-safe live status snapshot for CLI status displays and Platinum GUI tables.
    public func snapshot() -> TimeLordServerSnapshot {
        TimeLordServerSnapshot(
            isRunning: isRunning,
            serverName: configuration.serverName,
            interface: interfaceName,
            boundAddress: serverAddress,
            timeZoneMode: configuration.timeZoneMode,
            requestsServed: requestsServed,
            invalidRequests: invalidRequests,
            recentSyncs: recentSyncs,
            startedAt: startedAt
        )
    }

    // MARK: - Receive Loop

    /// Continuously poll `serverIO.readDDP()` until stopped or cancelled.
    private func runReadLoop() async {
        guard let io = serverIO else { return }
        while !Task.isCancelled && isRunning {
            do {
                if let datagram = try await io.readDDP() {
                    await handleIncomingDatagram(datagram)
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            } catch is CancellationError {
                break
            } catch AppleTalkIOError.deviceClosed {
                break
            } catch {
                if isRunning {
                    timeLordLogger.debug("TimeLordServer read error: \(error)")
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

    /// Takes over the address that a self-addressing transport has now. TashTalk picks its node after
    /// the port opens, and a LocalTalk node learns its network number only from a router's RTMP
    /// broadcast (*Inside AppleTalk, 2nd Ed.*, Ch. 4 and 5), which may be long after the start.
    private func refreshStandaloneAddress() async {
        guard isStandaloneMode,
              let selfAddressing = serverIO as? any AppleTalkSelfAddressingIO,
              let live = await selfAddressing.acquiredLocalAddress(), live.network != 0,
              let known = serverAddress, known.network != live.network || known.node != live.node else { return }
        serverAddress = AppleTalkAddress(network: live.network, node: live.node, socket: known.socket)
    }

    /// Filter and dispatch an incoming DDP datagram to standalone NBP NIS handling or ATP handling.
    private func handleIncomingDatagram(_ datagram: AppleTalkDatagram) async {
        await refreshStandaloneAddress()
        guard let srvAddr = serverAddress else { return }

        if isStandaloneMode {
            // Standalone mode sees all cable traffic: accept unicast to our node, cable broadcast 0xFF,
            // and Phase 2 zone-multicast NBP LkUp packets addressed to node 0x00 on NIS socket 2
            // (Inside AppleTalk Ch. 7 & Ch. 8).
            let isNBPLookupForLocalNet = datagram.destinationNode == 0x00
                && (datagram.destinationNet == srvAddr.network || datagram.destinationNet == 0)
                && datagram.protocolType == DDPConstants.protocolNBP
                && datagram.destinationSocket == NBPConstants.nisSocket
            let isForUs = datagram.destinationNode == srvAddr.node
                || datagram.destinationNode == 0xFF
                || isNBPLookupForLocalNet
            guard isForUs else { return }

            // Drop looped-back echoes of our own transmitted packets.
            let isOwnEcho = datagram.sourceNode == srvAddr.node
                && (datagram.sourceNet == srvAddr.network || datagram.sourceNet == 0)
            if isOwnEcho { return }

            // Answer NBP lookups on SAS socket 2 (NIS, Inside AppleTalk Ch. 7 p. 7-10 & App. C Fig. C-4).
            if datagram.protocolType == DDPConstants.protocolNBP
                && datagram.destinationSocket == NBPConstants.nisSocket {
                await handleStandaloneNBPRequest(datagram, serverAddress: srvAddr)
                return
            }

            guard datagram.destinationSocket == srvAddr.socket else { return }
        }

        // Dispatch DDP protocol type 3 (ATP, Inside AppleTalk Ch. 9 & App. C Fig. C-3) to TimeLord.
        if datagram.protocolType == DDPConstants.protocolATP {
            await handleATPDatagram(datagram)
        }
    }

    // MARK: - Standalone NBP Responder

    /// Answer NBP `LkUp` (`0x02`) and router-forwarded `FwdReq` (`0x04`) queries matching
    /// `<serverName>:TimeLord@<zone>` per *Inside AppleTalk, 2nd Ed.*, Ch. 7 (pp. 7-10–7-17)
    /// and Ch. 8 (p. 8-20).
    private func handleStandaloneNBPRequest(_ datagram: AppleTalkDatagram, serverAddress: AppleTalkAddress) async {
        var payload = datagram.payload
        guard let firstByte = payload.first else { return }
        // NBP byte 0 high nibble = function (1=BrRq, 2=LkUp, 3=LkUp-Reply, 4=FwdReq; Ch. 7 p. 7-15).
        let nbpFunc = (firstByte >> 4) & 0x0F
        guard nbpFunc == NBPConstants.lookup || nbpFunc == NBPConstants.fwdReq else { return }

        let isForwarded = (nbpFunc == NBPConstants.fwdReq)
        if isForwarded {
            // Normalize FwdReq nibble -> LkUp so NBPParser parses the identical tuple wire layout.
            var normalized = Data(payload)
            normalized[0] = (NBPConstants.lookup << 4) | (normalized[0] & 0x0F)
            payload = normalized
        }
        guard let (id, req) = NBPParser.parseLookupRequest(payload) else { return }

        let zoneMatches: Bool
        if (serverIO?.isNonExtendedLocalTalk ?? false) || (isForwarded && (configuration.zone.isEmpty || configuration.zone == "*")) {
            // Inside AppleTalk, 2nd Ed., Ch. 4 p. 4-7 & Ch. 7 p. 7-11: non-extended LocalTalk
            // transports (LToUDP / TashTalk) and router-forwarded FwdReq packets accept any zone
            // in incoming NBP LkUp (also required for System 6 tardis sending Chooser's STR -4096).
            zoneMatches = true
        } else {
            zoneMatches = AppleTalkNameCodec.matchesNBPZone(
                pattern: req.zone,
                entityZone: configuration.zone,
                localZone: learnedLocalZone
            )
        }
        guard zoneMatches else { return }

        let primaryName = NBPNameMatcher.fitted(configuration.serverName)
        guard AppleTalkNameCodec.matchesNBPField(pattern: req.type, value: TimeLordConstants.nbpType),
              AppleTalkNameCodec.matchesNBPField(pattern: req.object, value: primaryName) else {
            return
        }

        // Ch. 7 p. 7-17: LkUp-Reply tuples always carry "*" in the zone field.
        let tuple = NBPTuple(
            network: serverAddress.network,
            node: serverAddress.node,
            socket: serverAddress.socket,
            object: primaryName,
            type: TimeLordConstants.nbpType,
            zone: "*"
        )
        let reply = NBPBuilder.lookupReplyPacket(id: id, tuples: [tuple])

        // Ch. 8 p. 8-20: reply directly to the internet address embedded in the NBP request tuple
        // (essential when a router forwarded the request via FwdReq from another network).
        guard let requester = NBPParser.replyAddress(for: req, in: datagram) else { return }

        let isDirectLocal = (requester.network == datagram.sourceNet || requester.network == 0)
            && requester.node == datagram.sourceNode
        if let local = serverIO as? LocalAppleTalkService,
           isDirectLocal,
           let mac = datagram.linkSource {
            try? await local.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply,
                replyingTo: mac
            )
        } else {
            try? await serverIO?.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply
            )
        }
    }

    // MARK: - ATP Transaction Handling (Inside AppleTalk Ch. 9)

    /// Process a single ATP packet (`TReq` or `TRel`) for TimeLord per *Inside AppleTalk, 2nd Ed.*,
    /// Ch. 9 (pp. 9-5–9-8, 9-15, 9-24–9-25) and Netatalk `timelord.c`.
    private func handleATPDatagram(_ datagram: AppleTalkDatagram) async {
        guard let atp = TimeLordATPHeader.parse(datagram.payload) else { return }
        let requester = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        // Ch. 9 pp. 9-6, 9-25: on receiving TRel, remove the matching RspCB and free cached response.
        if atp.isRelease {
            xoCache.removeValue(forKey: XOKey(requester: requester, transactionID: atp.transactionID))
            return
        }

        // Ignore TResp or malformed control codes sent to the server socket.
        guard atp.isRequest else { return }

        let now = clock()
        // Ch. 9 p. 9-25: expire any RspCB whose release timer has elapsed since last activity.
        if !xoCache.isEmpty {
            xoCache = xoCache.filter { now.timeIntervalSince($0.value.lastActivityAt) < $0.value.releaseTimeout }
        }

        // Ch. 9 pp. 9-6–9-7, 9-24–9-25: if an XO TReq matches an active RspCB, retransmit the
        // cached TResp without re-executing the command and reset the RspCB release timer.
        let xoKey = XOKey(requester: requester, transactionID: atp.transactionID)
        if atp.isXO, var cached = xoCache[xoKey] {
            cached.lastActivityAt = now
            xoCache[xoKey] = cached
            await sendReply(cached.payload, to: requester, replyingTo: datagram.linkSource)
            return
        }

        let request = TimeLordRequest.parse(atpHeader: atp)
        let response: TimeLordResponse
        let clientAddrStr = "\(requester.network).\(requester.node).\(requester.socket)"

        if request.command == TimeLordConstants.commandGetTime {
            let macTime = TimeLordEpoch.macSeconds(
                from: now,
                mode: configuration.timeZoneMode,
                timeZone: timeZone
            )
            response = .ok(macTimestamp: macTime)
            requestsServed += 1

            let record = TimeLordSyncRecord(
                id: nextSyncID,
                timestamp: now,
                clientAddress: clientAddrStr,
                clientName: request.clientName,
                context: request.context,
                servedMacTime: macTime,
                succeeded: true
            )
            nextSyncID += 1
            recordSync(record)

            timeLordLogger.debug(
                "TimeLord TL_GETTIME from \(request.clientName ?? clientAddrStr) -> macTime=\(macTime) (\(configuration.timeZoneMode.rawValue))"
            )
            await onEvent?(.timeServed(record))
        } else {
            response = .bad(message: TimeLordConstants.badRequestMessage)
            invalidRequests += 1
            timeLordLogger.warning("TimeLord invalid command \(request.command) from \(clientAddrStr)")
            await onEvent?(.invalidRequest(command: request.command, client: requester))
        }

        let replyPayload = response.encodeATPResponse(transactionID: atp.transactionID)
        if atp.isXO {
            // Requester addresses are unauthenticated, so bound the RspCBs that lost or missing
            // TRels leave behind. Losing one is harmless: every request here is read-only.
            if xoCache.count >= Self.maxCachedReplies,
               let oldest = xoCache.min(by: { $0.value.lastActivityAt < $1.value.lastActivityAt }) {
                xoCache.removeValue(forKey: oldest.key)
            }
            // Ch. 9 pp. 9-15, 9-24: store RspCB with release timer from TReq CI bits 2..0 (30s..8m).
            xoCache[xoKey] = CachedXOReply(
                payload: replyPayload,
                lastActivityAt: now,
                releaseTimeout: atp.trelTimeoutSeconds
            )
        }

        await sendReply(replyPayload, to: requester, replyingTo: datagram.linkSource)
    }

    /// Prepend a sync record to the bounded `recentSyncs` ring (max 50 entries).
    private func recordSync(_ record: TimeLordSyncRecord) {
        recentSyncs.insert(record, at: 0)
        if recentSyncs.count > Self.maxRecentSyncs {
            recentSyncs.removeLast(recentSyncs.count - Self.maxRecentSyncs)
        }
    }

    /// Transmit an ATP `TResp` back to `destination`, reusing direct link MAC when supported.
    private func sendReply(
        _ payload: Data,
        to destination: AppleTalkAddress,
        replyingTo linkSource: [UInt8]?
    ) async {
        guard let srvAddr = serverAddress, let io = serverIO else { return }
        if let direct = io as? any AppleTalkDirectReplying, let mac = linkSource {
            try? await direct.sendDDPReplies(
                destination: destination,
                protocolType: DDPConstants.protocolATP,
                payloads: [payload],
                replyingTo: mac
            )
        } else if let local = io as? LocalAppleTalkService, let mac = linkSource {
            try? await local.sendDDP(
                destination: destination,
                sourceSocket: srvAddr.socket,
                protocolType: DDPConstants.protocolATP,
                payload: payload,
                replyingTo: mac
            )
        } else {
            try? await io.sendDDP(
                destination: destination,
                sourceSocket: srvAddr.socket,
                protocolType: DDPConstants.protocolATP,
                payload: payload
            )
        }
    }
}

// MARK: - TimeLord Client Helper

/// Errors thrown by ``TimeLordClient/query(io:localSocket:serverAddress:transactionID:xo:clientName:timeout:)``.
public enum TimeLordClientError: Error, LocalizedError, Sendable {
    /// No matching ATP `TResp` arrived before the query deadline.
    case timeout
    /// Server replied with `TL_BAD` (`10`) and the enclosed error message.
    case badRequest(String)
    /// Received an ATP `TResp` whose TimeLord payload failed wire validation.
    case malformedResponse

    /// Human-readable error message.
    public var errorDescription: String? {
        switch self {
        case .timeout:
            return "Timed out waiting for a TimeLord response."
        case .badRequest(let msg):
            return "TimeLord server rejected request: \(msg.isEmpty ? "Bad request" : msg)"
        case .malformedResponse:
            return "Received a malformed TimeLord ATP response."
        }
    }
}

/// Successful output of a ``TimeLordClient`` ATP time query.
public struct TimeLordQueryResult: Sendable, Equatable {
    /// Responding TimeLord server internet socket address.
    public let serverAddress: AppleTalkAddress
    /// Raw 32-bit unsigned Classic Mac epoch seconds returned in `TL_OK`.
    public let macTimestamp: UInt32
    /// Measured client-side round-trip duration in seconds.
    public let roundTripSeconds: TimeInterval

    /// Convert `macTimestamp` into a Swift `Date` interpreting it under `mode` and `timeZone`.
    public func date(mode: TimeLordTimeZoneMode, timeZone: TimeZone = .current) -> Date {
        TimeLordEpoch.date(fromMacSeconds: macTimestamp, mode: mode, timeZone: timeZone)
    }
}

/// Minimal TimeLord ATP requester client for verifying servers from CLI (`aft time query`) and tests.
///
/// Implements the ATP requester retry and XO `TRel` release lifecycle per
/// *Inside AppleTalk, Second Edition*, Ch. 9 (pp. 9-5–9-7, 9-22–9-23).
public enum TimeLordClient {
    /// Send a `TL_GETTIME` ATP `TReq` to `serverAddress`, retrying every 1 second until a matching
    /// `TResp` arrives or `timeout` elapses. Sends `TRel` automatically when `xo == true`.
    public static func query(
        io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        serverAddress: AppleTalkAddress,
        transactionID: UInt16 = UInt16.random(in: 1...65535),
        xo: Bool = false,
        clientName: String? = nil,
        timeout: Duration = .seconds(3)
    ) async throws -> TimeLordQueryResult {
        let reqPayload = TimeLordRequest.buildGetTimeATPRequest(
            transactionID: transactionID,
            xo: xo,
            atBoot: false,
            clientMacTime: clientName != nil ? TimeLordEpoch.macSeconds(from: Date(), mode: .local) : nil,
            clientName: clientName
        )

        let startTime = Date()
        let deadline = ContinuousClock.now + timeout

        try await io.sendDDP(
            destination: serverAddress,
            sourceSocket: localSocket,
            protocolType: DDPConstants.protocolATP,
            payload: reqPayload
        )

        var lastSend = ContinuousClock.now
        while ContinuousClock.now < deadline {
            if let datagram = try await io.readDDP() {
                // Match DDP type 3 (ATP), our local reply socket, TResp, and exact TID (Ch. 9 p. 9-23).
                guard datagram.protocolType == DDPConstants.protocolATP,
                      datagram.destinationSocket == localSocket,
                      isFromServer(datagram, serverAddress),
                      let atp = TimeLordATPHeader.parse(datagram.payload),
                      atp.isResponse,
                      atp.transactionID == transactionID else {
                    continue
                }
                if xo {
                    // Ch. 9 pp. 9-6, 9-23: release responder's XO RspCB once all response packets arrive.
                    let trel = TimeLordATPHeader.buildRelease(transactionID: transactionID)
                    try? await io.sendDDP(
                        destination: serverAddress,
                        sourceSocket: localSocket,
                        protocolType: DDPConstants.protocolATP,
                        payload: trel
                    )
                }
                guard let parsed = TimeLordResponse.parse(atpHeader: atp) else {
                    throw TimeLordClientError.malformedResponse
                }
                switch parsed {
                case .ok(let macTS):
                    return TimeLordQueryResult(
                        serverAddress: serverAddress,
                        macTimestamp: macTS,
                        roundTripSeconds: Date().timeIntervalSince(startTime)
                    )
                case .bad(let message):
                    throw TimeLordClientError.badRequest(message)
                }
            } else {
                // Ch. 9 p. 9-5 & Fig. 9-2: retransmit TReq on client retry interval (1 s) until response/timeout.
                if ContinuousClock.now - lastSend >= .seconds(1) {
                    try? await io.sendDDP(
                        destination: serverAddress,
                        sourceSocket: localSocket,
                        protocolType: DDPConstants.protocolATP,
                        payload: reqPayload
                    )
                    lastSend = ContinuousClock.now
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        throw TimeLordClientError.timeout
    }

    /// Whether a response came from the server that was asked. A transaction ID is only unique
    /// between two sockets (*Inside AppleTalk*, 2nd Ed., Ch. 9 p. 9-8), so without this check any
    /// node could set the clock by guessing 16 bits. Network `0` means "this network" on either
    /// side (Ch. 4 p. 4-7).
    private static func isFromServer(_ datagram: AppleTalkDatagram, _ server: AppleTalkAddress) -> Bool {
        datagram.sourceNode == server.node
            && datagram.sourceSocket == server.socket
            && (datagram.sourceNet == server.network || datagram.sourceNet == 0 || server.network == 0)
    }
}

// MARK: - Private Text Helper

/// Trim leading/trailing whitespace and newlines (WASI-safe without `CharacterSet`).
private func trimWhitespace(_ string: String) -> String {
    var slice = string[...]
    while let first = slice.first, first.isWhitespace || first.isNewline {
        slice = slice.dropFirst()
    }
    while let last = slice.last, last.isWhitespace || last.isNewline {
        slice = slice.dropLast()
    }
    return String(slice)
}
