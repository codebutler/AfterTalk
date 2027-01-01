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
    /// Ch. 4 p. 4-5) on a shared node, or ``TimeLordConstants/defaultStandaloneSocket`` (`204`) on a
    /// transport of the server's own.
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
    /// The networks that the server runs on, with its address on each.
    public let networks: [AppleTalkServedNetwork]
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
        networks: [AppleTalkServedNetwork],
        timeZoneMode: TimeLordTimeZoneMode,
        requestsServed: UInt64,
        invalidRequests: UInt64,
        recentSyncs: [TimeLordSyncRecord],
        startedAt: Date?
    ) {
        self.isRunning = isRunning
        self.serverName = serverName
        self.networks = networks
        self.timeZoneMode = timeZoneMode
        self.requestsServed = requestsServed
        self.invalidRequests = invalidRequests
        self.recentSyncs = recentSyncs
        self.startedAt = startedAt
    }
}

// MARK: - TimeLord Server Actor

/// AppleTalk ATP TimeLord server. It listens on one socket, of a node that it shares or of a
/// transport of its own (`AppleTalkServerLink`), which also answers name lookups for it.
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
    private static let maxRecentSyncs = 50

    /// Immutable server configuration provided at initialization.
    public let configuration: TimeLordServerConfiguration
    private let link: AppleTalkServerLink
    private let interfaceName: String
    private let socketNumber: UInt8?
    private let clock: @Sendable () -> Date
    private let timeZone: TimeZone
    private let onEvent: (@Sendable (TimeLordServerEvent) async -> Void)?

    private var socket: (any AppleTalkServerSocket)?
    private var startedAt: Date?

    private var readerTask: Task<Void, Never>?
    private var responder = ATPResponder()

    private var nextSyncID: UInt64 = 1
    private var requestsServed: UInt64 = 0
    private var invalidRequests: UInt64 = 0
    private var recentSyncs: [TimeLordSyncRecord] = []

    /// Create a TimeLord server on a node that is running already.
    ///
    /// - Parameter firstSyncID: Where ``TimeLordSyncRecord/id`` starts, to tell servers apart.
    public init(
        node: any AppleTalkSocketSource,
        interface: String = "node",
        configuration: TimeLordServerConfiguration = TimeLordServerConfiguration(),
        firstSyncID: UInt64 = 1,
        clock: (@Sendable () -> Date)? = nil,
        timeZone: TimeZone = .current,
        onEvent: (@Sendable (TimeLordServerEvent) async -> Void)? = nil
    ) {
        self.nextSyncID = firstSyncID
        self.link = .shared(node)
        self.interfaceName = interface
        self.socketNumber = configuration.socket
        self.configuration = configuration
        self.clock = clock ?? { Date() }
        self.timeZone = timeZone
        self.onEvent = onEvent
    }

    /// Create a TimeLord server on a transport that nothing else reads from.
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
        self.link = AppleTalkServerLink(io: io, interface: interface, address: localAddress, ownsIO: ownsIO)
        self.interfaceName = interface
        self.socketNumber = configuration.socket ?? TimeLordConstants.defaultStandaloneSocket
        self.configuration = configuration
        self.clock = clock ?? { Date() }
        self.timeZone = timeZone
        self.onEvent = onEvent
    }

    /// Bound AppleTalk internet socket address while running, or `nil` when stopped. It changes when
    /// the transport learns its network number from a router.
    public var listeningAddress: AppleTalkAddress? { socket?.boundAddress }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start the TimeLord server, bind an ATP socket, register `<name>:TimeLord@<zone>`,
    /// and begin answering ATP time requests.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        if let socket { return socket.boundAddress }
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

        let socket = try await link.open(socket: socketNumber)
        guard lifecycleGeneration == gen else {
            // `stop()` came meanwhile and has closed what this server owns.
            await socket.close()
            throw CancellationError()
        }
        do {
            try socket.registerNBPName(object: primaryName, type: TimeLordConstants.nbpType, zone: configuration.zone)
        } catch {
            await link.close(socket)
            throw error
        }
        self.socket = socket
        startedAt = clock()
        readerTask = Task { [weak self] in
            // Ends when the socket closes.
            while !Task.isCancelled, let datagram = try? await socket.readDDP() {
                await self?.handleIncomingDatagram(datagram)
            }
        }

        let bound = socket.boundAddress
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
        let open = socket
        socket = nil
        startedAt = nil
        readerTask?.cancel()
        readerTask = nil
        responder.removeAll()
        await link.close(open)
        guard open != nil else { return }
        await onEvent?(.stopped)
    }

    /// Return an actor-safe live status snapshot for CLI status displays and Platinum GUI tables.
    public func snapshot() -> TimeLordServerSnapshot {
        TimeLordServerSnapshot(
            isRunning: socket != nil,
            serverName: configuration.serverName,
            networks: [AppleTalkServedNetwork(interface: interfaceName, address: socket?.boundAddress)],
            timeZoneMode: configuration.timeZoneMode,
            requestsServed: requestsServed,
            invalidRequests: invalidRequests,
            recentSyncs: recentSyncs,
            startedAt: startedAt
        )
    }

    // MARK: - Receive Loop

    private func handleIncomingDatagram(_ datagram: AppleTalkDatagram) async {
        // DDP protocol type 3 (ATP, Inside AppleTalk Ch. 9 & App. C Fig. C-3).
        if socket != nil, datagram.protocolType == DDPConstants.protocolATP {
            await handleATPDatagram(datagram)
        }
    }

    // MARK: - ATP Transaction Handling (Inside AppleTalk Ch. 9)

    /// Process a single ATP packet (`TReq` or `TRel`) for TimeLord per *Inside AppleTalk, 2nd Ed.*,
    /// Ch. 9 (pp. 9-5–9-8, 9-15, 9-24–9-25) and Netatalk `timelord.c`.
    private func handleATPDatagram(_ datagram: AppleTalkDatagram) async {
        let transaction: ATPRequest
        switch responder.receive(datagram) {
        case .request(let new):
            transaction = new
        case .repeated(let old, packets: let packets):
            // Ch. 9 p. 9-24: answered from the kept reply, without doing the work again.
            await sendReply(packets, to: old)
            return
        case nil:
            return
        }
        let requester = transaction.requester
        let now = clock()

        let request = TimeLordRequest.parse(atpHeader: transaction.packet)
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

        let packet = response.encodeATPResponse(transactionID: transaction.packet.transactionID)
        await sendReply(responder.reply(to: transaction, packets: [packet]), to: transaction)
    }

    /// Prepend a sync record to the bounded `recentSyncs` ring (max 50 entries).
    private func recordSync(_ record: TimeLordSyncRecord) {
        recentSyncs.insert(record, at: 0)
        if recentSyncs.count > Self.maxRecentSyncs {
            recentSyncs.removeLast(recentSyncs.count - Self.maxRecentSyncs)
        }
    }

    /// Send an answer to the socket that asked.
    private func sendReply(_ packets: [Data], to transaction: ATPRequest) async {
        guard let socket else { return }
        try? await socket.sendReply(
            packets,
            to: transaction.requester,
            from: socket.boundAddress.socket,
            protocolType: DDPConstants.protocolATP,
            replyingTo: transaction.linkSource
        )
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
        let answer: ATPHeader
        do {
            answer = try await io.atpRequest(reqPayload, to: serverAddress, from: localSocket, timeout: timeout)
        } catch ATPRequesterError.timeout {
            throw TimeLordClientError.timeout
        }
        guard let parsed = TimeLordResponse.parse(atpHeader: answer) else {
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
