// PAPServer.swift
// PAPProtocol
//
// Virtual LaserWriter / PAP print spooler server implementing Inside AppleTalk
// Ch. 10 (Fig. 10-2 arbitration state machine, SLS status/open handling,
// per-connection Rs sockets) and Ch. 14 (PostScript DSC 2.0 query responder).

public import Foundation
public import AppleTalkCore
import Logging

private let papServerLogger = Logger(label: "com.codebutler.aftertalk.pap.server")

// MARK: - Configuration & Received Job

/// Name, type, zone and limits of a printer that AfterTalk offers on the network.
public struct PAPServerConfiguration: Sendable, Equatable {
    public var printerName: String
    public var printerType: ClassicPrinterType
    public var nbpType: String
    public var additionalNBPTypes: [String]
    public var zone: String
    public var flowQuantum: UInt8
    public var maxConcurrentJobs: Int
    public var idleStatus: String
    public var busyStatus: String
    /// Raw PAP status payload bytes sent while idle (`Status` and `OpenConnReply`).
    ///
    /// For `.imageWriterII` / `.imageWriterLQ`, defaults to ``ImageWriterStatusBitmask/idleColor``
    /// (`[0x80, 0x00]`, per `AppleTalk ImageWriter` v7.0.1 `PDEF 5` `FUN_0000137a` `_BitTst`).
    /// For `.deskWriter`, defaults to `"status:idle\r"` (`DW 3.1` `PDEF 100` `FUN_00000b3c`).
    public var idleStatusBytes: Data
    /// Raw PAP status payload bytes sent while busy (`Status` and `OpenConnReply`).
    public var busyStatusBytes: Data
    /// CR-terminated ASCII response sent when an `.imageWriterLQ` client issues the
    /// interactive `ESC ?` (`0x1B 0x3F`) device identification query
    /// (`LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` `FUN_00001820` / `0x1dac` / `0x1ce6`).
    ///
    /// Must start with `"LQ"` and end with `"\r"` or the driver aborts with Alert `-8136`.
    /// Default `"LQC\r"` advertises a color-ribbon-capable ImageWriter LQ.
    public var imageWriterLQDeviceIDResponse: String
    public var slsSocket: UInt8
    public var timing: PAPTiming
    public var printerProfile: PostScriptPrinterProfile
    /// Maximum bytes accepted for one job. A client that sends more is disconnected and its job
    /// is discarded: PAP (*Inside AppleTalk* Ch. 10) announces no job length to check up front.
    public var maxJobBytes: Int

    /// Default for ``maxJobBytes`` (256 MiB, the same as the LPR data file cap).
    public static let defaultMaxJobBytes = 256 * 1024 * 1024

    public init(
        printerName: String? = nil,
        printerType: ClassicPrinterType = .laserWriter,
        nbpType: String? = nil,
        additionalNBPTypes: [String]? = nil,
        zone: String = "*",
        flowQuantum: UInt8 = PAPConstants.defaultFlowQuantum,
        maxConcurrentJobs: Int = 1,
        idleStatus: String? = nil,
        busyStatus: String? = nil,
        idleStatusBytes: Data? = nil,
        busyStatusBytes: Data? = nil,
        imageWriterLQDeviceIDResponse: String = "LQC\r",
        slsSocket: UInt8? = nil,
        timing: PAPTiming = .standard,
        printerProfile: PostScriptPrinterProfile = .laserWriter16_600PS,
        maxJobBytes: Int = PAPServerConfiguration.defaultMaxJobBytes
    ) {
        self.maxJobBytes = max(1, maxJobBytes)
        self.printerType = printerType
        self.printerName = printerName ?? printerType.defaultPrinterName
        self.nbpType = nbpType ?? printerType.nbpType
        self.additionalNBPTypes = additionalNBPTypes ?? printerType.aliasNBPTypes
        self.zone = zone
        self.flowQuantum = PAPFlowQuantum.clamp(flowQuantum)
        self.maxConcurrentJobs = max(1, maxConcurrentJobs)
        self.idleStatus = idleStatus ?? printerType.defaultIdleStatus
        self.busyStatus = busyStatus ?? printerType.defaultBusyStatus
        if let explicitIdleBytes = idleStatusBytes {
            self.idleStatusBytes = explicitIdleBytes
        } else if let explicitIdleText = idleStatus, printerType.hasTextStatus {
            self.idleStatusBytes = Data(AppleTalkNameCodec.encode(explicitIdleText, maxBytes: PAPConstants.maxStatusStringLength))
        } else {
            self.idleStatusBytes = printerType.defaultIdleStatusBytes
        }
        if let explicitBusyBytes = busyStatusBytes {
            self.busyStatusBytes = explicitBusyBytes
        } else if let explicitBusyText = busyStatus, printerType.hasTextStatus {
            self.busyStatusBytes = Data(AppleTalkNameCodec.encode(explicitBusyText, maxBytes: PAPConstants.maxStatusStringLength))
        } else {
            self.busyStatusBytes = printerType.defaultBusyStatusBytes
        }
        self.imageWriterLQDeviceIDResponse = imageWriterLQDeviceIDResponse
        self.slsSocket = slsSocket ?? printerType.defaultSLSSocket
        self.timing = timing
        self.printerProfile = printerProfile
    }

    /// All NBP entity types advertised by this virtual printer (canonical `nbpType` + any aliases).
    public var allAdvertisedNBPTypes: [String] {
        var result = [nbpType]
        for alias in additionalNBPTypes where !result.contains(where: { $0.caseInsensitiveCompare(alias) == .orderedSame }) {
            result.append(alias)
        }
        return result
    }

    /// The names of this printer's listening socket: one per advertised type (`PAPRegName`, *Inside
    /// AppleTalk, 2nd Ed.*, Ch. 10 p. 10-20).
    var nbpNames: [NBPName] {
        let object = NBPNameMatcher.fitted(printerName)
        return allAdvertisedNBPTypes.map { NBPName(object: object, type: $0, zone: zone) }
    }
}

/// A complete print job with its sender and what its PostScript comments say about it.
public struct PAPReceivedJob: Sendable, Equatable {
    public let id: UUID
    public let data: Data
    public let metadata: PostScriptMetadata
    public let sourceAddress: AppleTalkAddress
    public let receivedAt: Date
    public let printerType: ClassicPrinterType
    public let printerName: String

    public init(
        id: UUID = UUID(),
        data: Data,
        metadata: PostScriptMetadata,
        sourceAddress: AppleTalkAddress,
        receivedAt: Date = Date(),
        printerType: ClassicPrinterType = .laserWriter,
        printerName: String = ""
    ) {
        self.id = id
        self.data = data
        self.metadata = metadata
        self.sourceAddress = sourceAddress
        self.receivedAt = receivedAt
        self.printerType = printerType
        self.printerName = printerName
    }
}

// MARK: - Server Arbitration State Machine (Inside AppleTalk Fig. 10-2)

/// State of a print server's arbitration between waiting workstations (*Inside AppleTalk, 2nd Ed.*, Fig.
/// 10-2).
public enum PAPServerState: Equatable, Sendable {
    case blocked
    case waiting
    case arbitration
    case unblocked
}

/// One workstation's `OpenConn` request that takes part in arbitration (*Inside AppleTalk, 2nd Ed.*, Ch.
/// 10).
public struct PAPArbitrationCandidate: Equatable, Sendable {
    public let requester: AppleTalkAddress
    public let transactionID: UInt16
    public let request: PAPOpenConnRequest
    public let linkSource: [UInt8]?

    public init(
        requester: AppleTalkAddress,
        transactionID: UInt16,
        request: PAPOpenConnRequest,
        linkSource: [UInt8]? = nil
    ) {
        self.requester = requester
        self.transactionID = transactionID
        self.request = request
        self.linkSource = linkSource
    }
}

/// What the server does with an `OpenConn` request. The workstation that has waited longest wins (*Inside
/// AppleTalk, 2nd Ed.*, Ch. 10).
public enum PAPArbitrationAction: Equatable, Sendable {
    case replyBusy(PAPArbitrationCandidate)
    case startArbitration
    case hold
    case displace(rejected: PAPArbitrationCandidate)
    case acceptImmediately(PAPArbitrationCandidate)
}

/// Pure, deterministic PAP server arbitration state machine per Inside AppleTalk Ch. 10 Fig. 10-2.
public struct PAPArbitrationStateMachine: Sendable {
    public private(set) var state: PAPServerState = .blocked
    public let maxConcurrentJobs: Int
    public private(set) var availableSlots: Int = 0
    public private(set) var candidates: [PAPArbitrationCandidate] = []

    public init(maxConcurrentJobs: Int = 1) {
        self.maxConcurrentJobs = max(1, maxConcurrentJobs)
    }

    /// Issue `count` pending `GetNextJob` slots (transitions `Blocked` -> `Waiting`).
    public mutating func openJobSlots(_ count: Int? = nil) {
        let target = min(maxConcurrentJobs, availableSlots + (count ?? maxConcurrentJobs))
        availableSlots = target
        if state == .blocked && availableSlots > 0 {
            state = .waiting
        }
    }

    /// Handle an incoming `OpenConn` request according to Fig. 10-2.
    public mutating func receiveOpenConn(_ incoming: PAPArbitrationCandidate) -> PAPArbitrationAction {
        switch state {
        case .blocked:
            return .replyBusy(incoming)

        case .waiting:
            guard availableSlots > 0 else {
                state = .blocked
                return .replyBusy(incoming)
            }
            candidates = [incoming]
            state = .arbitration
            return .startArbitration

        case .arbitration:
            // Deduplicate retransmission from an already-held candidate (same peer + ConnID or same peer + TID)
            if let existingIndex = candidates.firstIndex(where: {
                $0.requester == incoming.requester
                    && ($0.transactionID == incoming.transactionID || $0.request.connID == incoming.request.connID)
            }) {
                // Keep the latest TID / WaitTime from the same candidate
                candidates[existingIndex] = incoming
                return .hold
            }

            // Free arbitration slot available?
            if candidates.count < availableSlots {
                candidates.append(incoming)
                return .hold
            }

            // Compare WaitTime against all currently held candidates
            if let minIdx = candidates.indices.min(by: { candidates[$0].request.waitTime < candidates[$1].request.waitTime }),
               incoming.request.waitTime > candidates[minIdx].request.waitTime {
                let displaced = candidates[minIdx]
                candidates[minIdx] = incoming
                return .displace(rejected: displaced)
            } else {
                return .replyBusy(incoming)
            }

        case .unblocked:
            guard availableSlots > 0 else {
                state = .blocked
                return .replyBusy(incoming)
            }
            availableSlots -= 1
            if availableSlots == 0 {
                state = .blocked
            }
            return .acceptImmediately(incoming)
        }
    }

    /// Complete the 2-second arbitration window, returning the winning candidates
    /// and advancing to `Blocked` (0 remaining slots) or `Unblocked` (>= 1 remaining slots).
    public mutating func finishArbitration() -> [PAPArbitrationCandidate] {
        guard state == .arbitration else { return [] }
        let winners = candidates
        candidates.removeAll()
        availableSlots = max(0, availableSlots - winners.count)
        state = availableSlots == 0 ? .blocked : .unblocked
        return winners
    }

    /// Release a completed job slot (transitions `Blocked` -> `Waiting` per Fig. 10-2).
    public mutating func jobCompleted() {
        if availableSlots < maxConcurrentJobs {
            availableSlots += 1
        }
        if state == .blocked && availableSlots > 0 {
            state = .waiting
        }
    }

    /// Close server and reject any held candidates.
    public mutating func reset() -> [PAPArbitrationCandidate] {
        let held = candidates
        candidates.removeAll()
        availableSlots = 0
        state = .blocked
        return held
    }
}

// MARK: - Connections on the listening socket

/// One connection of a print server whose transport has a single socket (`XPCDDPDatagramIO`, where the
/// macOS helper binds only that one). The listening socket is then the connection's socket too, and the
/// server sorts what arrives there by ConnID.
private final class PAPSharedSocketIO: AppleTalkDatagramIO, AppleTalkDirectReplying {
    private let socket: any AppleTalkServerSocket
    private let queue = DatagramQueue(capacity: 256)

    init(socket: any AppleTalkServerSocket) { self.socket = socket }

    var isClosed: Bool { queue.isClosed }
    func deliver(_ datagram: AppleTalkDatagram) { queue.push(datagram) }

    func open(interface: String, promiscuous: Bool) async throws {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    /// Ends this connection only: the socket stays open for the others.
    func close() async { queue.close() }

    func sendDDP(
        destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data
    ) async throws {
        guard !isClosed else { throw AppleTalkIOError.deviceClosed }
        try await socket.sendDDP(
            destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload
        )
    }

    func sendDDPBatch(
        destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]
    ) async throws {
        guard !isClosed else { throw AppleTalkIOError.deviceClosed }
        try await socket.sendDDPBatch(
            destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payloads: payloads
        )
    }

    func sendDDPReplies(
        destination: AppleTalkAddress, protocolType: UInt8, payloads: [Data], replyingTo hardwareAddress: [UInt8]?
    ) async throws {
        guard !isClosed else { throw AppleTalkIOError.deviceClosed }
        try await socket.sendDDPReplies(
            destination: destination, protocolType: protocolType, payloads: payloads, replyingTo: hardwareAddress
        )
    }

    func readDDP() async throws -> AppleTalkDatagram? { try await queue.pop() }
}

// MARK: - PAP Server

/// Virtual LaserWriter / PAP server actor.
///
/// Its sockets come from an `AppleTalkNode`, or from an ``AppleTalkSocketHost`` over any other transport
/// (`LocalAppleTalkService`, `XPCDDPDatagramIO`, `LToUDPService`, `AURPTunnelService`). It listens on
/// one (SLS) and opens another for each connection (Rs), as in *Inside AppleTalk, 2nd Ed.*, Ch. 10.
public actor PAPServer {
    public let configuration: PAPServerConfiguration
    private let source: any AppleTalkSocketSource
    /// The host that this server made for its own transport, and starts and stops.
    private let ownHost: AppleTalkSocketHost?
    /// The listening socket to ask for, or `nil` for a free one.
    private let listeningSocket: UInt8?
    private var virtualLaserWriter: VirtualLaserWriterState
    private var queryResponder: PostScriptQueryResponder {
        PostScriptQueryResponder(profile: virtualLaserWriter.effectiveProfile)
    }
    private let onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)?

    private var arbitration: PAPArbitrationStateMachine
    private var arbitrationTask: Task<Void, Never>?

    private var listener: (any AppleTalkServerSocket)?
    /// Connections by ConnID, on a transport that has only the listening socket.
    private var sharedConnections: [UInt8: PAPSharedSocketIO] = [:]
    private var activeConnections: [UUID: PAPConnection] = [:]
    private var activeJobTasks: [UUID: Task<Void, Never>] = [:]
    private let deliveries = PrintJobDeliveries()
    /// Candidates that won arbitration and are currently awaiting dynamic socket allocation (`openSocket()`),
    /// tracked across actor suspension so duplicate `OpenConn` retransmissions never trigger false `.printerBusy`.
    private var acceptingCandidates: [PAPArbitrationCandidate] = []

    private var customStatus: String?
    private var customStatusBytes: Data?
    private var isRunning = false
    private var readerTask: Task<Void, Never>?

    /// A server on a free socket of `node`.
    public init(
        node: AppleTalkNode,
        configuration: PAPServerConfiguration = PAPServerConfiguration(),
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil
    ) {
        self.init(source: node, listeningSocket: nil, configuration: configuration, onJobReceived: onJobReceived)
    }

    /// A server that has a transport for itself.
    /// - Parameters:
    ///   - localAddress: Use this address instead of acquiring one.
    ///   - ownsIO: Open and close `io` with the server. Otherwise it is open already.
    public init(
        io: any AppleTalkDatagramIO,
        interface: String,
        localAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true,
        configuration: PAPServerConfiguration = PAPServerConfiguration(),
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil
    ) {
        var options = AppleTalkSocketHost.Options(ownsTransport: ownsIO, address: localAddress)
        options.probeSocket = configuration.slsSocket
        options.routerProbeTimeout = .seconds(1)
        let host = AppleTalkSocketHost(io: io, interface: interface, options: options)
        self.init(
            source: host, ownHost: host, listeningSocket: configuration.slsSocket,
            configuration: configuration, onJobReceived: onJobReceived
        )
    }

    /// A server that shares `source` with others, for ``PAPMultiPrinterServer``.
    init(
        source: any AppleTalkSocketSource,
        ownHost: AppleTalkSocketHost? = nil,
        listeningSocket: UInt8?,
        configuration: PAPServerConfiguration,
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)?
    ) {
        self.source = source
        self.ownHost = ownHost
        self.listeningSocket = listeningSocket
        self.configuration = configuration
        self.virtualLaserWriter = VirtualLaserWriterState(
            profile: configuration.printerProfile,
            printerName: configuration.printerName
        )
        self.onJobReceived = onJobReceived
        self.arbitration = PAPArbitrationStateMachine(maxConcurrentJobs: configuration.maxConcurrentJobs)
    }

    /// The address of the listening socket (SLS) now, once started. It changes when the transport learns
    /// its network number.
    public var listeningAddress: AppleTalkAddress? { listener?.boundAddress }

    /// Current arbitration state (`Blocked` / `Waiting` / `Arbitration` / `Unblocked`).
    public var serverState: PAPServerState { arbitration.state }

    /// Current number of active job connections.
    public var activeJobCount: Int { activeConnections.count }

    /// Current PAP status string reported in `Status` and `OpenConnReply`.
    public var currentStatus: String {
        if let customStatus, !customStatus.isEmpty {
            return customStatus
        }
        return activeConnections.isEmpty ? configuration.idleStatus : configuration.busyStatus
    }

    /// Current raw PAP status bytes emitted on the wire in `Status` and `OpenConnReply`.
    ///
    /// For `.imageWriterII` and `.imageWriterLQ`, returns the authentic 2-byte binary bitmask
    /// (`[0x80, 0x00]` idle color / `[0x80, 0x80]` busy color per `PDEF 5` `FUN_0000137a`).
    /// For `.deskWriter`, returns `"status:idle\r"` / `"status:busy\r"` (`PDEF 100` `FUN_00000b3c`).
    public var currentStatusBytes: Data {
        if let customStatusBytes, !customStatusBytes.isEmpty {
            return customStatusBytes
        }
        if let customStatus, !customStatus.isEmpty {
            return Data(AppleTalkNameCodec.encode(customStatus, maxBytes: PAPConstants.maxStatusStringLength))
        }
        return activeConnections.isEmpty ? configuration.idleStatusBytes : configuration.busyStatusBytes
    }

    /// Update the server's text status string (equivalent to PAP `HeresStatus`).
    public func setStatus(_ status: String?) {
        self.customStatus = status
        if status != nil {
            self.customStatusBytes = nil
        }
    }

    /// Update the server's raw binary status payload (for ImageWriter II/LQ bitmasks).
    public func setStatusBytes(_ statusBytes: Data?) {
        self.customStatusBytes = statusBytes
        if statusBytes != nil {
            self.customStatus = nil
        }
    }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start listening on SLS, register NBP `"<printerName>:LaserWriter@<zone>"`,
    /// and begin accepting `SendStatus` and `OpenConn` requests.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        if isRunning, let listener { return listener.boundAddress }
        guard !isStarting else {
            throw PAPError.alreadyConnected
        }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        try await ownHost?.start()
        // After a `stop()` meanwhile, the host is stopped already and may be in use by a later start.
        guard lifecycleGeneration == gen else { throw CancellationError() }
        let socket: any AppleTalkServerSocket
        do {
            socket = try await source.bindSocket(listeningSocket)
        } catch {
            if lifecycleGeneration == gen { await ownHost?.stop() }
            throw error
        }
        guard lifecycleGeneration == gen else {
            await socket.close()
            throw CancellationError()
        }
        do {
            try socket.replaceNBPNames(configuration.nbpNames)
        } catch {
            await socket.close()
            await ownHost?.stop()
            throw error
        }

        listener = socket
        isRunning = true
        arbitration.openJobSlots(configuration.maxConcurrentJobs)

        readerTask = Task { [weak self] in
            await self?.runSLSLoop(socket)
        }

        let bound = socket.boundAddress
        papServerLogger.info(
            "PAPServer '\(configuration.printerName):\(configuration.nbpType)@\(configuration.zone)' listening on \(bound.network).\(bound.node).\(bound.socket)"
        )
        return bound
    }

    /// Stop the PAP server, cancel arbitration, close active connections, and release SLS.
    ///
    /// Returns once jobs that had arrived completely are delivered. A job cut off by the stop is dropped.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning else {
            await ownHost?.stop() // Ends a start that is still going on.
            return
        }
        isRunning = false

        arbitrationTask?.cancel()
        arbitrationTask = nil
        acceptingCandidates.removeAll()
        let rejected = arbitration.reset()
        for cand in rejected {
            await sendOpenConnReply(to: cand, serverSocket: 0, result: .printerBusy)
        }

        readerTask?.cancel()
        readerTask = nil

        let jobs = Array(activeJobTasks.values)
        activeJobTasks.removeAll()
        for task in jobs {
            task.cancel()
        }

        let conns = Array(activeConnections.values)
        activeConnections.removeAll()
        for conn in conns {
            await conn.close()
        }
        await deliveries.finishAll()

        await listener?.close()
        listener = nil
        sharedConnections.removeAll()
        await ownHost?.stop()
    }

    // MARK: - SLS Loop

    private func runSLSLoop(_ socket: any AppleTalkServerSocket) async {
        // A read fails only when the socket or its transport is closed.
        while !Task.isCancelled, isRunning, let datagram = try? await socket.readDDP() {
            await handleIncomingDatagram(datagram)
        }
    }

    private func handleIncomingDatagram(_ datagram: AppleTalkDatagram) async {
        guard datagram.protocolType == PAPConstants.ddpProtocolType,
              let header = ATPHeader(data: datagram.payload) else { return }

        // With a single socket, everything for the connections arrives here too: all but `SendStatus` and
        // `OpenConn`. A release (ATP `TRel`) does not name its connection, so each one gets it.
        if source.hasSingleSocket {
            if header.isRelease {
                sharedConnections.values.forEach { $0.deliver(datagram) }
                return
            }
            if let function = header.papFunction, function != .sendStatus && function != .openConn {
                sharedConnections[header.connID]?.deliver(datagram)
                return
            }
        }

        guard header.isRequest, let function = header.papFunction else { return }

        let requester = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        switch function {
        case .sendStatus:
            guard header.userByte(0) == 0 else { return }
            papServerLogger.debug("PAPServer '\(configuration.printerName)' RX SendStatus from \(requester) tid=\(header.transactionID) replyStatusLen=\(currentStatusBytes.count)")
            let reply = PAPWire.buildStatus(transactionID: header.transactionID, statusBytes: currentStatusBytes)
            await sendSLSPacket(reply, to: requester, replyingTo: datagram.linkSource)

        case .openConn:
            guard let openReq = PAPWire.parseOpenConn(header) else {
                papServerLogger.debug("PAPServer '\(configuration.printerName)' RX invalid OpenConn from \(requester) payload=\(header.payload.count)B")
                return
            }
            papServerLogger.debug("PAPServer '\(configuration.printerName)' RX OpenConn from \(requester) connID=\(openReq.connID) rw=\(openReq.workstationSocket) q=\(openReq.flowQuantum) wait=\(openReq.waitTime)")
            let candidate = PAPArbitrationCandidate(
                requester: requester,
                transactionID: header.transactionID,
                request: openReq,
                linkSource: datagram.linkSource
            )
            await handleOpenConn(candidate)

        default:
            break
        }
    }

    // MARK: - Arbitration & Connection Establishment

    private func handleOpenConn(_ candidate: PAPArbitrationCandidate) async {
        // Inside AppleTalk, 2nd Ed., Ch. 10 (pp. 10-7–10-9): OpenConn is an ATP XO
        // transaction. If a client retransmits OpenConn after we already accepted it and
        // transitioned to `.blocked` (e.g., under CPU contention when the first OpenConnReply
        // raced the client's retry timer), replay OpenConnReply(NoError) for the existing
        // connection rather than falsely rejecting the same client with `.printerBusy`.
        let candidatePeer = AppleTalkAddress(
            network: candidate.requester.network,
            node: candidate.requester.node,
            socket: candidate.request.workstationSocket
        )
        if let existing = activeConnections.values.first(where: {
            $0.connID == candidate.request.connID && $0.peerAddress == candidatePeer
        }) {
            await sendOpenConnReply(to: candidate, serverSocket: existing.localSocket, result: .noError)
            return
        }
        if acceptingCandidates.contains(where: {
            $0.requester == candidate.requester
                && ($0.transactionID == candidate.transactionID || $0.request.connID == candidate.request.connID)
        }) {
            // Already won arbitration and awaiting socket allocation; let the in-flight accept send the reply.
            return
        }

        let action = arbitration.receiveOpenConn(candidate)
        switch action {
        case .replyBusy(let rejected):
            await sendOpenConnReply(to: rejected, serverSocket: 0, result: .printerBusy)

        case .startArbitration:
            let duration = configuration.timing.arbitrationDuration
            arbitrationTask?.cancel()
            arbitrationTask = Task { [weak self] in
                try? await Task.sleep(for: duration)
                guard !Task.isCancelled else { return }
                await self?.completeArbitration()
            }

        case .hold:
            break

        case .displace(let rejected):
            await sendOpenConnReply(to: rejected, serverSocket: 0, result: .printerBusy)

        case .acceptImmediately(let winner):
            acceptingCandidates.append(winner)
            await acceptCandidate(winner)
        }
    }

    private func completeArbitration() async {
        arbitrationTask = nil
        let winners = arbitration.finishArbitration()
        acceptingCandidates.append(contentsOf: winners)
        for winner in winners {
            await acceptCandidate(winner)
        }
    }

    private func acceptCandidate(_ candidate: PAPArbitrationCandidate) async {
        let removeAccepting: () -> Void = {
            if let idx = self.acceptingCandidates.firstIndex(where: {
                $0.requester == candidate.requester
                    && $0.transactionID == candidate.transactionID
                    && $0.request.connID == candidate.request.connID
            }) {
                self.acceptingCandidates.remove(at: idx)
            }
        }
        guard isRunning else {
            removeAccepting()
            await sendOpenConnReply(to: candidate, serverSocket: 0, result: .printerBusy)
            return
        }

        guard let (rsSocket, connIO) = await openConnectionSocket(connID: candidate.request.connID) else {
            removeAccepting()
            arbitration.jobCompleted()
            await sendOpenConnReply(to: candidate, serverSocket: 0, result: .printerBusy)
            return
        }

        // Re-check `isRunning` after socket allocation so stop()-during-accept never leaks a live socket/task.
        guard isRunning else {
            removeAccepting()
            await connIO.close()
            return
        }

        let workstationPeer = AppleTalkAddress(
            network: candidate.requester.network,
            node: candidate.requester.node,
            socket: candidate.request.workstationSocket
        )
        let conn = PAPConnection(
            io: connIO,
            ownsSocket: true,
            connID: candidate.request.connID,
            localSocket: rsSocket,
            peerAddress: workstationPeer,
            localFlowQuantum: configuration.flowQuantum,
            peerFlowQuantum: candidate.request.flowQuantum,
            timing: configuration.timing
        )

        let jobID = UUID()
        activeConnections[jobID] = conn
        removeAccepting()
        await conn.start()

        guard isRunning, activeConnections[jobID] != nil else {
            activeConnections.removeValue(forKey: jobID)
            await conn.close()
            return
        }

        // Send OpenConnReply(NoError, Rs, serverFlowQuantum, status)
        await sendOpenConnReply(to: candidate, serverSocket: rsSocket, result: .noError)

        guard isRunning, activeConnections[jobID] != nil else {
            activeConnections.removeValue(forKey: jobID)
            await conn.close()
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            // Give Classic Mac PAP drivers (e.g. `DW 3.1 (AppleTalk)` `PAP 0`) a brief moment
            // to process `OpenConnReply` and arm their `Rw` socket before the server's initial
            // `SendData(seq=1)` arrives, avoiding a 15-second ATP retransmit stall.
            try? await Task.sleep(for: .milliseconds(50))
            await self.runJob(jobID: jobID, connection: conn, sourceAddress: workstationPeer)
        }
        activeJobTasks[jobID] = task
    }

    /// The socket for a new connection (Rs): one of its own, or a share of the listening socket where
    /// the transport has no other.
    private func openConnectionSocket(connID: UInt8) async -> (number: UInt8, io: any AppleTalkDatagramIO)? {
        guard source.hasSingleSocket else {
            guard let socket = try? await source.bindSocket(nil) else { return nil }
            return (socket.boundAddress.socket, socket)
        }
        sharedConnections = sharedConnections.filter { !$0.value.isClosed }
        guard let listener, sharedConnections[connID] == nil else { return nil }
        let shared = PAPSharedSocketIO(socket: listener)
        sharedConnections[connID] = shared
        return (listener.boundAddress.socket, shared)
    }

    private func sendOpenConnReply(
        to candidate: PAPArbitrationCandidate,
        serverSocket: UInt8,
        result: PAPResultCode
    ) async {
        // Per `DW 3.1 (AppleTalk)` `PDEF 100` `FUN_00000b3c` / `FUN_00000d48`, the DeskWriter
        // driver parses the status string returned inside `OpenConnReply(NoError)` and stalls
        // with "Waiting for DeskWriter ...; status: printing." if it sees `"status:busy\r"`.
        // When accepting a connection (`result == .noError`), report idle status unless a
        // custom status override is active; report busy status on `.printerBusy` rejections.
        let statusBytes: Data
        if let customStatusBytes, !customStatusBytes.isEmpty {
            statusBytes = customStatusBytes
        } else if let customStatus, !customStatus.isEmpty {
            statusBytes = Data(AppleTalkNameCodec.encode(customStatus, maxBytes: PAPConstants.maxStatusStringLength))
        } else {
            statusBytes = (result == .noError) ? configuration.idleStatusBytes : configuration.busyStatusBytes
        }
        let reply = PAPWire.buildOpenConnReply(
            transactionID: candidate.transactionID,
            connID: candidate.request.connID,
            serverSocket: serverSocket,
            flowQuantum: configuration.flowQuantum,
            result: result,
            statusBytes: statusBytes
        )
        papServerLogger.debug("PAPServer '\(configuration.printerName)' TX OpenConnReply to \(candidate.requester) rs=\(serverSocket) res=\(result) status='\(String(decoding: statusBytes, as: UTF8.self))'")
        await sendSLSPacket(reply, to: candidate.requester, replyingTo: candidate.linkSource)
    }

    private func sendSLSPacket(_ payload: Data, to destination: AppleTalkAddress, replyingTo mac: [UInt8]?) async {
        try? await listener?.sendDDPReplies(
            destination: destination, protocolType: DDPConstants.protocolATP, payloads: [payload], replyingTo: mac
        )
    }

    // MARK: - Job Execution (DSC Query + Print Job)

    private func runJob(
        jobID: UUID,
        connection: PAPConnection,
        sourceAddress: AppleTalkAddress
    ) async {
        var accumulated = Data()
        var receivedEOF = false
        var answeredInteractiveQuery = false
        var sentReplyEOF = false
        // Per Inside AppleTalk Ch. 14 p. 14-12, PostScript DSC 2.0/3.0 queries apply only to LaserWriter.
        let handleDSCQueries = configuration.printerType.supportsPostScriptDSCQueries
        // Per `LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` (`FUN_00001820`, `0x1dac`, `0x1ce6`),
        // the LQ driver posts an async PAPRead and sends `ESC ?` (0x1B 0x3F) at job start & end,
        // expecting `"LQ[C][E/Fn][P]\r"` or aborting with Alert -8136 (0xE038).
        let handleLQDeviceQuery = configuration.printerType.supportsImageWriterLQDeviceQuery
        // Per `DW 3.1 (AppleTalk)` `CODE 8157` (`FUN_00000590`, `FUN_000008a2`, `FUN_00000c10`),
        // the DeskWriter driver posts an async PAPRead (`PDEF 100` `FUN_00001140`) and sends
        // `ESC * r 0 K` / `ESC * r + 2 K` / `ESC * r + 3 K` queries expecting `ESC \ <id> k <len> K <payload> \r`.
        let handleDeskWriterQuery = configuration.printerType.supportsDeskWriterDeviceQuery

        do {
            // Outer multi-document loop: Mac OS 9.2.2 LaserWriter 8 (`PrintingLib` over Open
            // Transport PAP) uses PAP `EOF=1` as a per-query TSDU boundary and issues multiple
            // sequential EOF-delimited DSC queries over a single PAP connection (e.g. Query #1
            // `RBIUAMListQuery`, followed by `SendData(seq=2)` + `rUaSpooler` / PPD auto-setup
            // queries). Per Inside AppleTalk Ch. 10 pp. 10-10–10-11 (and Netatalk `papd`), PAP
            // is pull-driven and connection teardown is client-driven: after replying to a DSC
            // query with `EOF=1`, the server MUST loop back to `connection.read()` (`SendData`)
            // until the client sends `CloseConn` (which throws `PAPError.connectionClosed`).
            while !Task.isCancelled {
                accumulated.removeAll(keepingCapacity: true)
                receivedEOF = false
                sentReplyEOF = false

                while !Task.isCancelled && !receivedEOF {
                    let result = try await connection.read()
                    receivedEOF = result.eof

                    // Handle ImageWriter LQ interactive `ESC ?` (0x1B 0x3F) bidirectional device query.
                    // Both job-start (`FUN_00001dac`) and job-end (`FUN_00001ce6`) flush pending output
                    // first and transmit `ESC ?` as a standalone 2-byte PAPWrite, so matching an exact
                    // 2-byte `[0x1B, 0x3F]` chunk avoids false positives inside 24-pin raster payloads.
                    if handleLQDeviceQuery, result.data == Self.imageWriterLQQueryBytes {
                        let reply = Data(configuration.imageWriterLQDeviceIDResponse.utf8)
                        try await connection.writeAll(reply, eof: receivedEOF)
                        answeredInteractiveQuery = true
                        if receivedEOF {
                            sentReplyEOF = true
                        }
                        continue
                    }

                    // Handle HP DeskWriter 3.1 bidirectional PCL3 queries (`CODE 8157` `FUN_000008a2`/`0c10`).
                    if handleDeskWriterQuery, !result.data.isEmpty {
                        let replies = Self.deskWriterQueryReplies(for: result.data)
                        if !replies.isEmpty {
                            for reply in replies {
                                papServerLogger.debug("PAPServer '\(configuration.printerName)' TX DeskWriter query reply (\(reply.count)B)")
                                try await connection.writeAll(reply, eof: receivedEOF)
                            }
                            answeredInteractiveQuery = true
                            if receivedEOF {
                                sentReplyEOF = true
                            }
                            // Do not accumulate standalone query chunks as raster print data.
                            if Self.isPureDeskWriterQueryChunk(result.data) {
                                continue
                            }
                        }
                    }
                    if !result.data.isEmpty {
                        guard accumulated.count + result.data.count <= configuration.maxJobBytes else {
                            papServerLogger.warning(
                                "PAPServer '\(configuration.printerName)' discarding job from \(sourceAddress): larger than \(configuration.maxJobBytes) bytes"
                            )
                            await connection.close()
                            finishJob(jobID: jobID)
                            return
                        }
                        accumulated.append(result.data)
                    }

                    // Handle interactive PostScript DSC queries sent without PAP EOF.
                    // 1) Pre-job queries (e.g. rUaSpooler) without a `%!PS-Adobe-... Query` header
                    //    expect an inline reply (`eof: false`) followed by the actual print job.
                    // 2) Classic Mac LaserWriter 8 Auto Setup sends `%!PS-Adobe-3.0 Query ... flush %%EOF`
                    //    with PAP `EOF = 0` and blocks waiting for the query reply before sending
                    //    PAP `EOF = 1` or `CloseConn` (verified live on System 7.5.5 LaserWriter 8).
                    // Only the start of a transfer can be a query: a longer one is a print job, and
                    // re-reading it after every 4 KB read would take quadratic time.
                    if handleDSCQueries,
                       !receivedEOF,
                       !accumulated.isEmpty,
                       accumulated.count <= Self.maxInteractiveQueryBytes,
                       !virtualLaserWriter.isUtilityPayload(accumulated),
                       queryResponder.isQueryDocument(accumulated) {
                        if startsWithQueryHeader(accumulated) {
                            if endsWithPostScriptEOF(accumulated) {
                                let reply = queryResponder.respond(to: accumulated)
                                if !reply.isEmpty {
                                    try await connection.writeAll(reply, eof: true)
                                    sentReplyEOF = true
                                }
                                accumulated.removeAll(keepingCapacity: true)
                                answeredInteractiveQuery = true
                            }
                        } else if queryResponder.hasCompleteQueryBlock(accumulated) {
                            let reply = queryResponder.respond(to: accumulated)
                            if !reply.isEmpty {
                                try await connection.writeAll(reply, eof: false)
                            }
                            accumulated.removeAll(keepingCapacity: true)
                            answeredInteractiveQuery = true
                        }
                    }
                }

                if handleDSCQueries && !accumulated.isEmpty && virtualLaserWriter.isUtilityPayload(accumulated) {
                    let reply = virtualLaserWriter.handleUtilityPayload(accumulated)
                    try await connection.writeAll(reply, eof: true)
                    answeredInteractiveQuery = true
                    continue
                } else if handleDSCQueries && !accumulated.isEmpty && queryResponder.isQueryDocument(accumulated) {
                    let reply = queryResponder.respond(to: accumulated)
                    try await connection.writeAll(reply, eof: true)
                    answeredInteractiveQuery = true
                    // Do NOT unilaterally send `CloseConn`: wait for the next EOF-delimited DSC
                    // query (or client `CloseConn`) by looping back to `connection.read()`.
                    continue
                } else if !accumulated.isEmpty {
                    // The server stopped in the middle of the transfer.
                    guard receivedEOF || !Task.isCancelled else { break }
                    // Standard print job: signal EOF back to workstation so it closes cleanly
                    let data = accumulated
                    let acknowledge = !sentReplyEOF
                    await deliveries.start {
                        if acknowledge {
                            try? await connection.write(Data(), eof: true)
                        }
                        await connection.waitForPeerClose(timeout: .milliseconds(500))
                        await self.deliverJob(jobID: jobID, data: data, sourceAddress: sourceAddress, countsPages: true)
                    }.value
                    break
                } else if answeredInteractiveQuery || receivedEOF {
                    // Clean empty EOF after interactive query or empty job: keep the peer-close
                    // grace brief so LaserWriter 8's immediate post-query SendStatus / print OpenConn
                    // sees the printer back in idle state without hitting PrinterBusy.
                    if !sentReplyEOF {
                        try? await connection.write(Data(), eof: true)
                    }
                    await connection.waitForPeerClose(timeout: .milliseconds(50))
                    break
                } else {
                    break
                }
            }
        } catch PAPError.connectionClosed {
            // Peer closed after completing transfer (or aborted).
            // Note: Classic Mac `LQ AppleTalk ImageWriter` v7.0.1 (`PDEF 5` `FUN_00001984`) and
            // `AppleTalk ImageWriter` v7.0.1 send all print chunks with PAP `EOF = 0`, verify the
            // end-of-job `ESC ?` response, and then issue `CloseConn` without ever setting PAP EOF.
            let allowCloseWithoutEOF = !handleDSCQueries
            if !accumulated.isEmpty
                && (!handleDSCQueries || !queryResponder.isQueryDocument(accumulated))
                // When the server itself closed the connection, a job without EOF is cut off.
                && (receivedEOF || (allowCloseWithoutEOF && !Task.isCancelled)) {
                let data = accumulated
                await deliveries.start {
                    await self.deliverJob(jobID: jobID, data: data, sourceAddress: sourceAddress, countsPages: false)
                }.value
            }
        } catch {
            papServerLogger.debug("PAPServer job \(jobID) ended with error: \(error)")
        }

        await connection.close()
        finishJob(jobID: jobID)
    }

    /// Describe a completely received job and hand it to `onJobReceived`.
    private func deliverJob(jobID: UUID, data: Data, sourceAddress: AppleTalkAddress, countsPages: Bool) async {
        let isPostScript = configuration.printerType.supportsPostScriptDSCQueries
        let metadata = isPostScript ? PostScriptMetadata.parse(data) : PostScriptMetadata()
        if countsPages && isPostScript {
            virtualLaserWriter.recordPrintedPages(metadata.pages ?? 1)
        }
        await onJobReceived?(PAPReceivedJob(
            id: jobID,
            data: data,
            metadata: metadata,
            sourceAddress: sourceAddress,
            receivedAt: Date(),
            printerType: configuration.printerType,
            printerName: configuration.printerName
        ))
    }

    /// Longest DSC query transfer answered before PAP EOF (*Inside AppleTalk* Ch. 14
    /// pp. 14-34–14-40: queries are short comment blocks, at most a few KB with a font list).
    private static let maxInteractiveQueryBytes = 65_536

    /// Two-byte ImageWriter LQ device identification query (`ESC ?`, `0x1B 0x3F`;
    /// `LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` `FUN_00001820` -> `FUN_00001cca`).
    private static let imageWriterLQQueryBytes = Data([0x1B, 0x3F])

    /// HP DeskWriter 3.1 bidirectional PCL3 query sequences (`DW 3.1 (AppleTalk)` `CODE 8157`
    /// `FUN_00000590`, `FUN_000008a2`, `FUN_00000c10`):
    /// - `ESC * r 0 K` (`\x1B*r0K`): Printer Model ID -> `ESC \ 0 k 5 K C2113 \r` (HP DeskWriter C).
    /// - `ESC * r + 2 K` (`\x1B*r+2K`): Pen/Cartridge status -> `ESC \ 2 k 4 K $HB0 \r` (Black pen installed & ready).
    /// - `ESC * r + 3 K` (`\x1B*r+3K`): 50-nozzle status -> `ESC \ 3 k 50 K <50x'G'> \r` (all 50 nozzles good).
    private static let deskWriterModelQuery = Data([0x1B, 0x2A, 0x72, 0x30, 0x4B]) // ESC * r 0 K
    private static let deskWriterPenQuery = Data([0x1B, 0x2A, 0x72, 0x2B, 0x32, 0x4B]) // ESC * r + 2 K
    private static let deskWriterNozzleQuery = Data([0x1B, 0x2A, 0x72, 0x2B, 0x33, 0x4B]) // ESC * r + 3 K

    /// Wire-format replies parsed by `DW 3.1 (AppleTalk)` `CODE 8157` `FUN_000008a2` + `FUN_00000c10`.
    internal static let deskWriterModelReply = Data("\u{1B}\\0k5KC2113\r".utf8)
    internal static let deskWriterPenReply = Data("\u{1B}\\2k4K$HB0\r".utf8)
    internal static let deskWriterNozzleReply = Data(("\u{1B}\\3k50K" + String(repeating: "G", count: 50) + "\r").utf8)

    /// Scans a received DeskWriter PAP chunk in order for `ESC * r 0 K`, `ESC * r + 2 K`,
    /// and `ESC * r + 3 K` bidirectional queries and returns the corresponding CR-terminated
    /// `ESC \ <id> k <len> K <payload> \r` replies (`DW 3.1 (AppleTalk)` `CODE 8157`).
    internal static func deskWriterQueryReplies(for chunk: Data) -> [Data] {
        // Avoid false positives inside large PCL3 raster payloads: DeskWriter bidirectional
        // queries are always short control chunks flushed immediately (`FUN_000006f2`).
        guard chunk.count <= 256 else { return [] }
        let bytes = Array(chunk)
        let queries: [(pattern: [UInt8], reply: Data)] = [
            (Array(deskWriterModelQuery), deskWriterModelReply),
            (Array(deskWriterPenQuery), deskWriterPenReply),
            (Array(deskWriterNozzleQuery), deskWriterNozzleReply),
        ]
        var replies: [Data] = []
        var i = 0
        while i < bytes.count {
            var matched = false
            if bytes[i] == 0x1B {
                for (pattern, reply) in queries {
                    if i + pattern.count <= bytes.count && bytes[i..<(i + pattern.count)].elementsEqual(pattern) {
                        replies.append(reply)
                        i += pattern.count
                        matched = true
                        break
                    }
                }
            }
            if !matched {
                i += 1
            }
        }
        return replies
    }

    /// Returns `true` when `chunk` consists solely of DeskWriter query/control bytes
    /// (`ESC * r ... K`, `ESC & p 0 A`, or whitespace) with no raster page data.
    internal static func isPureDeskWriterQueryChunk(_ chunk: Data) -> Bool {
        chunk == deskWriterModelQuery
            || chunk == deskWriterPenQuery
            || chunk == deskWriterNozzleQuery
    }
    private func finishJob(jobID: UUID) {
        activeConnections.removeValue(forKey: jobID)
        activeJobTasks.removeValue(forKey: jobID)
        if isRunning {
            arbitration.jobCompleted()
        }
    }

    private func startsWithQueryHeader(_ data: Data) -> Bool {
        guard let prefix = String(data: data.prefix(48), encoding: .utf8) else { return false }
        let firstLine = prefix.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).first ?? ""
        return firstLine.hasPrefix("%!") && firstLine.lowercased().contains("query")
    }

    /// Returns `true` when `data` ends with the PostScript DSC `%%EOF` marker (ignoring
    /// trailing CR/LF/space/NUL/Ctrl-D bytes; WASI-safe byte scan).
    private func endsWithPostScriptEOF(_ data: Data) -> Bool {
        var end = data.endIndex
        while end > data.startIndex {
            let b = data[data.index(before: end)]
            if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A || b == 0x04 || b == 0x00 {
                end = data.index(before: end)
            } else {
                break
            }
        }
        let marker: [UInt8] = [0x25, 0x25, 0x45, 0x4F, 0x46] // "%%EOF"
        let trimmedCount = data.distance(from: data.startIndex, to: end)
        guard trimmedCount >= marker.count else { return false }
        let start = data.index(end, offsetBy: -marker.count)
        return data[start..<end].elementsEqual(marker)
    }
}
