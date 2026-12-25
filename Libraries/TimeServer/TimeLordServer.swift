// TimeLordServer.swift
// TimeServer
//
// AppleTalk ATP TimeLord server (`<name>:TimeLord@<zone>`) compatible with
// Classic Mac System 6–8.1 Tardis / TimeLord CDEVs and Apple IIgs DaveX clients,
// plus a lightweight TimeLord ATP client for CLI queries and automated testing.

import Foundation
import AppleTalkCore
import Logging

private let timeLordLogger = Logger(label: "com.codebutler.aftertalk.timelord")

// MARK: - Configuration, Records, Events & Snapshot

public struct TimeLordServerConfiguration: Sendable, Equatable {
    public var serverName: String
    public var zone: String
    public var timeZoneMode: TimeLordTimeZoneMode
    /// Optional explicit DDP socket number. When `nil`, allocates a dynamic socket
    /// on `AppleTalkNode` or defaults to `TimeLordConstants.defaultStandaloneSocket` (204)
    /// in standalone mode.
    public var socket: UInt8?

    public init(
        serverName: String = TimeLordServerConfiguration.defaultServerName(),
        zone: String = "*",
        timeZoneMode: TimeLordTimeZoneMode = .gmt,
        socket: UInt8? = nil
    ) {
        self.serverName = serverName
        self.zone = zone
        self.timeZoneMode = timeZoneMode
        self.socket = socket
    }

    public static func defaultServerName() -> String {
        let host = ProcessInfo.processInfo.hostName
            .split(separator: ".")
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if host.isEmpty {
            return "AfterTalk"
        }
        return NBPNameMatcher.fitted(host)
    }
}

public struct TimeLordSyncRecord: Sendable, Equatable, Identifiable {
    public let id: UInt64
    public let timestamp: Date
    public let clientAddress: String
    public let clientName: String?
    public let context: TimeLordRequestContext?
    public let servedMacTime: UInt32
    public let succeeded: Bool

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

public enum TimeLordServerEvent: Sendable, Equatable {
    case started(address: AppleTalkAddress, interface: String)
    case timeServed(TimeLordSyncRecord)
    case invalidRequest(command: UInt32, client: AppleTalkAddress)
    case stopped
}

public struct TimeLordServerSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let serverName: String
    public let interface: String
    public let boundAddress: AppleTalkAddress?
    public let timeZoneMode: TimeLordTimeZoneMode
    public let requestsServed: UInt64
    public let invalidRequests: UInt64
    public let recentSyncs: [TimeLordSyncRecord]
    public let startedAt: Date?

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
public actor TimeLordServer {
    private enum Mode {
        case node(AppleTalkNode)
        case standalone(io: AppleTalkDatagramIO, interface: String, preferredAddress: AppleTalkAddress?, ownsIO: Bool)
    }

    private struct XOKey: Hashable {
        let requester: AppleTalkAddress
        let transactionID: UInt16
    }

    private struct CachedXOReply {
        let payload: Data
        let createdAt: Date
    }

    private static let maxRecentSyncs = 50
    private static let xoCacheTTL: TimeInterval = 30.0

    public let configuration: TimeLordServerConfiguration
    private let mode: Mode
    private let clock: @Sendable () -> Date
    private let timeZone: TimeZone
    private let onEvent: (@Sendable (TimeLordServerEvent) async -> Void)?

    private var serverIO: AppleTalkDatagramIO?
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

    /// Create a TimeLord server running on an existing `AppleTalkNode`.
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

    /// Create a standalone TimeLord server running directly over any `AppleTalkDatagramIO`.
    public init(
        io: AppleTalkDatagramIO,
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

    public var listeningAddress: AppleTalkAddress? { serverAddress }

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

        let primaryName = NBPNameMatcher.fitted(configuration.serverName)

        switch mode {
        case .node(let node):
            isStandaloneMode = false
            let socket = try await node.openSocket(configuration.socket)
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
            let acquired: AppleTalkAddress
            if let preferred = preferredAddress {
                try await io.setLocalAddress(network: preferred.network, node: preferred.node)
                acquired = preferred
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

    /// Stop the TimeLord server and release its AppleTalk socket.
    public func stop() async {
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

    /// Actor-safe live snapshot for CLI status displays and Platinum GUI tables.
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

    private func handleIncomingDatagram(_ datagram: AppleTalkDatagram) async {
        guard let srvAddr = serverAddress else { return }

        if isStandaloneMode {
            let isNBPLookupForLocalNet = datagram.destinationNode == 0x00
                && (datagram.destinationNet == srvAddr.network || datagram.destinationNet == 0)
                && datagram.protocolType == DDPConstants.protocolNBP
                && datagram.destinationSocket == NBPConstants.nisSocket
            let isForUs = datagram.destinationNode == srvAddr.node
                || datagram.destinationNode == 0xFF
                || isNBPLookupForLocalNet
            guard isForUs else { return }

            let isOwnEcho = datagram.sourceNode == srvAddr.node
                && (datagram.sourceNet == srvAddr.network || datagram.sourceNet == 0)
            if isOwnEcho { return }

            if datagram.protocolType == DDPConstants.protocolNBP
                && datagram.destinationSocket == NBPConstants.nisSocket {
                await handleStandaloneNBPRequest(datagram, serverAddress: srvAddr)
                return
            }

            guard datagram.destinationSocket == srvAddr.socket else { return }
        }

        if datagram.protocolType == DDPConstants.protocolATP {
            await handleATPDatagram(datagram)
        }
    }

    // MARK: - Standalone NBP Responder

    private func handleStandaloneNBPRequest(_ datagram: AppleTalkDatagram, serverAddress: AppleTalkAddress) async {
        var payload = datagram.payload
        guard let firstByte = payload.first else { return }
        let nbpFunc = (firstByte >> 4) & 0x0F
        guard nbpFunc == NBPConstants.lookup || nbpFunc == NBPConstants.fwdReq else { return }

        let isForwarded = (nbpFunc == NBPConstants.fwdReq)
        if isForwarded {
            var normalized = Data(payload)
            normalized[0] = (NBPConstants.lookup << 4) | (normalized[0] & 0x0F)
            payload = normalized
        }
        guard let (id, req) = NBPParser.parseLookupRequest(payload) else { return }

        let zoneMatches: Bool
        if isForwarded && (configuration.zone.isEmpty || configuration.zone == "*") {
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

        let tuple = NBPTuple(
            network: serverAddress.network,
            node: serverAddress.node,
            socket: serverAddress.socket,
            object: primaryName,
            type: TimeLordConstants.nbpType,
            zone: "*"
        )
        let reply = NBPBuilder.lookupReplyPacket(id: id, tuples: [tuple])

        let requester: AppleTalkAddress
        if req.node != 0 || req.socket != 0 {
            requester = AppleTalkAddress(network: req.network, node: req.node, socket: req.socket)
        } else {
            requester = AppleTalkAddress(
                network: datagram.sourceNet,
                node: datagram.sourceNode,
                socket: datagram.sourceSocket
            )
        }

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

    private func handleATPDatagram(_ datagram: AppleTalkDatagram) async {
        guard let atp = TimeLordATPHeader.parse(datagram.payload) else { return }
        let requester = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        // Handle ATP TRel: release cached XO response.
        if atp.isRelease {
            xoCache.removeValue(forKey: XOKey(requester: requester, transactionID: atp.transactionID))
            return
        }

        guard atp.isRequest else { return }

        let now = clock()
        if !xoCache.isEmpty {
            xoCache = xoCache.filter { now.timeIntervalSince($0.value.createdAt) < Self.xoCacheTTL }
        }

        // Handle XO duplicate TReq by re-sending cached TResp without re-executing.
        let xoKey = XOKey(requester: requester, transactionID: atp.transactionID)
        if atp.isXO, let cached = xoCache[xoKey] {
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
            xoCache[xoKey] = CachedXOReply(payload: replyPayload, createdAt: now)
        }

        await sendReply(replyPayload, to: requester, replyingTo: datagram.linkSource)
    }

    private func recordSync(_ record: TimeLordSyncRecord) {
        recentSyncs.insert(record, at: 0)
        if recentSyncs.count > Self.maxRecentSyncs {
            recentSyncs.removeLast(recentSyncs.count - Self.maxRecentSyncs)
        }
    }

    private func sendReply(
        _ payload: Data,
        to destination: AppleTalkAddress,
        replyingTo linkSource: [UInt8]?
    ) async {
        guard let srvAddr = serverAddress, let io = serverIO else { return }
        if let direct = io as? AppleTalkDirectReplying, let mac = linkSource {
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

public enum TimeLordClientError: Error, LocalizedError, Sendable {
    case timeout
    case badRequest(String)
    case malformedResponse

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

public struct TimeLordQueryResult: Sendable, Equatable {
    public let serverAddress: AppleTalkAddress
    public let macTimestamp: UInt32
    public let roundTripSeconds: TimeInterval

    public func date(mode: TimeLordTimeZoneMode, timeZone: TimeZone = .current) -> Date {
        TimeLordEpoch.date(fromMacSeconds: macTimestamp, mode: mode, timeZone: timeZone)
    }
}

/// Minimal TimeLord ATP client for verifying servers from CLI (`aft time query`) and tests.
public enum TimeLordClient {
    public static func query(
        io: AppleTalkDatagramIO,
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
            clientMacTime: clientName != nil ? TimeLordEpoch.macSeconds(from: Date(), mode: .gmt) : nil,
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
                guard datagram.protocolType == DDPConstants.protocolATP,
                      datagram.destinationSocket == localSocket,
                      let atp = TimeLordATPHeader.parse(datagram.payload),
                      atp.isResponse,
                      atp.transactionID == transactionID else {
                    continue
                }
                if xo {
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
}
