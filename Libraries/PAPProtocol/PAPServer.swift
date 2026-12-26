// PAPServer.swift
// PAPProtocol
//
// Virtual LaserWriter / PAP print spooler server implementing Inside AppleTalk
// Ch. 10 (Fig. 10-2 arbitration state machine, SLS status/open handling,
// per-connection Rs sockets) and Ch. 14 (PostScript DSC 2.0 query responder).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
import Logging

private let papServerLogger = Logger(label: "com.codebutler.aftertalk.pap.server")

// MARK: - Configuration & Received Job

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
    public var slsSocket: UInt8
    public var timing: PAPTiming
    public var printerProfile: PostScriptPrinterProfile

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
        slsSocket: UInt8? = nil,
        timing: PAPTiming = .standard,
        printerProfile: PostScriptPrinterProfile = .laserWriter16_600PS
    ) {
        self.printerType = printerType
        self.printerName = printerName ?? printerType.defaultPrinterName
        self.nbpType = nbpType ?? printerType.nbpType
        self.additionalNBPTypes = additionalNBPTypes ?? printerType.aliasNBPTypes
        self.zone = zone
        self.flowQuantum = PAPATPControl.clampFlowQuantum(flowQuantum)
        self.maxConcurrentJobs = max(1, maxConcurrentJobs)
        self.idleStatus = idleStatus ?? printerType.defaultIdleStatus
        self.busyStatus = busyStatus ?? printerType.defaultBusyStatus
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
}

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

public enum PAPServerState: Equatable, Sendable {
    case blocked
    case waiting
    case arbitration
    case unblocked
}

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

// MARK: - Standalone Socket Multiplexer (for AppleTalkDatagramIO mode)

internal final class PAPSocketMux: @unchecked Sendable {
    private let io: AppleTalkDatagramIO
    private let lock = PAPServerLock()
    private var queues: [UInt8: AsyncStream<AppleTalkDatagram>.Continuation] = [:]
    private var reservedSockets: Set<UInt8> = []
    private var nextDynamic: UInt8 = 128

    init(io: AppleTalkDatagramIO) {
        self.io = io
    }

    func bindFixedSocket(_ socket: UInt8) -> PAPMuxedSocketIO {
        lock.withLock {
            reservedSockets.insert(socket)
            let (stream, cont) = AsyncStream.makeStream(of: AppleTalkDatagram.self)
            queues[socket] = cont
            return PAPMuxedSocketIO(
                parentIO: io,
                socketNumber: socket,
                stream: stream,
                onClose: { [weak self] in self?.release(socket) }
            )
        }
    }

    func openDynamicSocket(excluding reserved: UInt8) -> (socket: UInt8, io: PAPMuxedSocketIO)? {
        openDynamicSocket(excludingSet: [reserved])
    }

    func openDynamicSocket(excludingSet extraReserved: Set<UInt8>) -> (socket: UInt8, io: PAPMuxedSocketIO)? {
        lock.withLock {
            let range = 128...254
            let count = range.count
            for step in 0..<count {
                let offset = (Int(nextDynamic) - 128 + step) % count
                let candidate = UInt8(128 + offset)
                if !extraReserved.contains(candidate) && !reservedSockets.contains(candidate) && queues[candidate] == nil {
                    nextDynamic = UInt8(128 + ((offset + 1) % count))
                    let (stream, cont) = AsyncStream.makeStream(of: AppleTalkDatagram.self)
                    queues[candidate] = cont
                    let muxIO = PAPMuxedSocketIO(
                        parentIO: io,
                        socketNumber: candidate,
                        stream: stream,
                        onClose: { [weak self] in self?.release(candidate) }
                    )
                    return (candidate, muxIO)
                }
            }
            return nil
        }
    }

    func route(_ datagram: AppleTalkDatagram) -> Bool {
        let cont: AsyncStream<AppleTalkDatagram>.Continuation? = lock.withLock {
            queues[datagram.destinationSocket]
        }
        guard let cont else { return false }
        cont.yield(datagram)
        return true
    }

    func release(_ socket: UInt8) {
        let cont: AsyncStream<AppleTalkDatagram>.Continuation? = lock.withLock {
            reservedSockets.remove(socket)
            return queues.removeValue(forKey: socket)
        }
        cont?.finish()
    }

    func closeAll() {
        let all: [AsyncStream<AppleTalkDatagram>.Continuation] = lock.withLock {
            let values = Array(queues.values)
            queues.removeAll()
            reservedSockets.removeAll()
            return values
        }
        for cont in all {
            cont.finish()
        }
    }
}

internal final class PAPMuxedSocketIO: AppleTalkDatagramIO, AppleTalkDirectReplying, @unchecked Sendable {
    private let parentIO: AppleTalkDatagramIO
    let socketNumber: UInt8
    private var iterator: AsyncStream<AppleTalkDatagram>.AsyncIterator
    private let onClose: @Sendable () -> Void
    private let lock = PAPServerLock()
    private var closed = false

    init(
        parentIO: AppleTalkDatagramIO,
        socketNumber: UInt8,
        stream: AsyncStream<AppleTalkDatagram>,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.parentIO = parentIO
        self.socketNumber = socketNumber
        self.iterator = stream.makeAsyncIterator()
        self.onClose = onClose
    }

    func open(interface: String, promiscuous: Bool) async throws {}

    func close() async {
        let shouldNotify: Bool = lock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
        if shouldNotify {
            onClose()
        }
    }

    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        if lock.withLock({ closed }) { throw AppleTalkIOError.deviceClosed }
        try await parentIO.sendDDP(destination: destination, sourceSocket: socketNumber, protocolType: protocolType, payload: payload)
    }

    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
        if lock.withLock({ closed }) { throw AppleTalkIOError.deviceClosed }
        try await parentIO.sendDDPBatch(destination: destination, sourceSocket: socketNumber, protocolType: protocolType, payloads: payloads)
    }

    func sendDDPReplies(
        destination: AppleTalkAddress, protocolType: UInt8, payloads: [Data], replyingTo hardwareAddress: [UInt8]?
    ) async throws {
        if lock.withLock({ closed }) { throw AppleTalkIOError.deviceClosed }
        if let direct = parentIO as? any AppleTalkDirectReplying, hardwareAddress != nil {
            try await direct.sendDDPReplies(
                destination: destination,
                protocolType: protocolType,
                payloads: payloads,
                replyingTo: hardwareAddress
            )
        } else if let local = parentIO as? LocalAppleTalkService, let mac = hardwareAddress {
            for payload in payloads {
                try await local.sendDDP(
                    destination: destination,
                    sourceSocket: socketNumber,
                    protocolType: protocolType,
                    payload: payload,
                    replyingTo: mac
                )
            }
        } else {
            try await parentIO.sendDDPBatch(
                destination: destination,
                sourceSocket: socketNumber,
                protocolType: protocolType,
                payloads: payloads
            )
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        if lock.withLock({ closed }) { throw AppleTalkIOError.deviceClosed }
        guard let next = await iterator.next() else {
            throw AppleTalkIOError.deviceClosed
        }
        return next
    }
}

private final class PAPServerLock: @unchecked Sendable {
    #if os(WASI)
    func withLock<T>(_ body: () throws -> T) rethrows -> T { try body() }
    #else
    private let lock = NSLock()
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
    #endif
}

// MARK: - PAP Server

/// Virtual LaserWriter / PAP server actor.
///
/// Can run either on a shared `AppleTalkNode` (registering NBP on the node's NIS and
/// allocating per-connection `Rs` sockets directly from the node) OR standalone over any
/// `AppleTalkDatagramIO` (`LocalAppleTalkService`, `XPCDDPDatagramIO`, `LToUDPService`, `AURPTunnelService`).
public actor PAPServer {
    private enum Mode {
        case node(AppleTalkNode)
        case standalone(io: AppleTalkDatagramIO, interface: String, preferredAddress: AppleTalkAddress?, ownsIO: Bool)
        /// Multiplexed under a `PAPMultiPrinterServer` sharing one `AppleTalkDatagramIO` and `PAPSocketMux`.
        case multiplexed(slsIO: AppleTalkDatagramIO, slsAddress: AppleTalkAddress, sharedMux: PAPSocketMux)
    }

    public let configuration: PAPServerConfiguration
    private let mode: Mode
    private let queryResponder: PostScriptQueryResponder
    private let onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)?

    private var arbitration: PAPArbitrationStateMachine
    private var arbitrationTask: Task<Void, Never>?

    private var slsIO: AppleTalkDatagramIO?
    private var slsAddress: AppleTalkAddress?
    private var learnedLocalZone: String?
    private var standaloneMux: PAPSocketMux?
    private var activeConnections: [UUID: PAPConnection] = [:]
    private var activeJobTasks: [UUID: Task<Void, Never>] = [:]

    private var customStatus: String?
    private var isRunning = false
    private var readerTask: Task<Void, Never>?

    /// Create a PAP server running on an `AppleTalkNode`.
    public init(
        node: AppleTalkNode,
        configuration: PAPServerConfiguration = PAPServerConfiguration(),
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil
    ) {
        self.mode = .node(node)
        self.configuration = configuration
        self.queryResponder = PostScriptQueryResponder(profile: configuration.printerProfile)
        self.onJobReceived = onJobReceived
        self.arbitration = PAPArbitrationStateMachine(maxConcurrentJobs: configuration.maxConcurrentJobs)
    }

    /// Create a standalone PAP server running over an `AppleTalkDatagramIO`.
    public init(
        io: AppleTalkDatagramIO,
        interface: String,
        localAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true,
        configuration: PAPServerConfiguration = PAPServerConfiguration(),
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil
    ) {
        self.mode = .standalone(io: io, interface: interface, preferredAddress: localAddress, ownsIO: ownsIO)
        self.configuration = configuration
        self.queryResponder = PostScriptQueryResponder(profile: configuration.printerProfile)
        self.onJobReceived = onJobReceived
        self.arbitration = PAPArbitrationStateMachine(maxConcurrentJobs: configuration.maxConcurrentJobs)
    }

    /// Internal initializer used by ``PAPMultiPrinterServer`` when multiplexing multiple virtual
    /// printers over one shared standalone `AppleTalkDatagramIO` and ``PAPSocketMux``.
    internal init(
        multiplexedSLSIO: AppleTalkDatagramIO,
        slsAddress: AppleTalkAddress,
        sharedMux: PAPSocketMux,
        configuration: PAPServerConfiguration,
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)?
    ) {
        self.mode = .multiplexed(slsIO: multiplexedSLSIO, slsAddress: slsAddress, sharedMux: sharedMux)
        self.configuration = configuration
        self.queryResponder = PostScriptQueryResponder(profile: configuration.printerProfile)
        self.onJobReceived = onJobReceived
        self.arbitration = PAPArbitrationStateMachine(maxConcurrentJobs: configuration.maxConcurrentJobs)
    }

    /// The bound SLS address (`net.node.socket`), once started.
    public var listeningAddress: AppleTalkAddress? { slsAddress }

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

    /// Update the server's status string (equivalent to PAP `HeresStatus`).
    public func setStatus(_ status: String?) {
        self.customStatus = status
    }

    /// Start listening on SLS, register NBP `"<printerName>:LaserWriter@<zone>"`,
    /// and begin accepting `SendStatus` and `OpenConn` requests.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        guard !isRunning else {
            return slsAddress ?? AppleTalkAddress(network: 0, node: 0, socket: configuration.slsSocket)
        }

        switch mode {
        case .node(let node):
            let socket = try await node.openSocket()
            let fittedName = NBPNameMatcher.fitted(configuration.printerName)
            // Inside AppleTalk Ch. 10 p. 10-20 (`PAPRegName`): register canonical NBP type and any aliases.
            for nbpType in configuration.allAdvertisedNBPTypes {
                try socket.registerNBPName(
                    object: fittedName,
                    type: nbpType,
                    zone: configuration.zone
                )
            }
            self.slsIO = socket
            self.slsAddress = socket.address

        case .standalone(let io, let interface, let preferredAddress, let ownsIO):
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
                    replySocket: configuration.slsSocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )
                acquired = addr
                self.learnedLocalZone = discovery.myZone
            }
            self.slsIO = io
            self.slsAddress = AppleTalkAddress(
                network: acquired.network,
                node: acquired.node,
                socket: configuration.slsSocket
            )
            self.standaloneMux = PAPSocketMux(io: io)

        case .multiplexed(let muxedSLSIO, let boundAddr, _):
            self.slsIO = muxedSLSIO
            self.slsAddress = boundAddr
        }

        isRunning = true
        arbitration.openJobSlots(configuration.maxConcurrentJobs)

        readerTask = Task { [weak self] in
            guard let self else { return }
            await self.runSLSLoop()
        }

        let bound = slsAddress!
        papServerLogger.info(
            "PAPServer '\(configuration.printerName):\(configuration.nbpType)@\(configuration.zone)' listening on \(bound.network).\(bound.node).\(bound.socket)"
        )
        return bound
    }

    /// Stop the PAP server, cancel arbitration, close active connections, and release SLS.
    public func stop() async {
        guard isRunning || slsIO != nil else { return }
        isRunning = false

        arbitrationTask?.cancel()
        arbitrationTask = nil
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

        standaloneMux?.closeAll()
        standaloneMux = nil

        switch mode {
        case .node, .multiplexed:
            await slsIO?.close()
        case .standalone(_, _, _, let ownsIO):
            if ownsIO {
                await slsIO?.close()
            }
        }
        slsIO = nil
        slsAddress = nil
    }

    // MARK: - SLS Loop

    private func runSLSLoop() async {
        guard let io = slsIO else { return }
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
                    papServerLogger.debug("PAPServer read error: \(error)")
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

    private func handleIncomingDatagram(_ datagram: AppleTalkDatagram) async {
        guard let slsAddr = slsAddress else { return }

        // In standalone mode, filter out foreign/echo frames, handle NBP LkUp/FwdReq, and route Rs packets
        if let mux = standaloneMux {
            let isNBPLookupForLocalNet = datagram.destinationNode == 0x00
                && (datagram.destinationNet == slsAddr.network || datagram.destinationNet == 0)
                && datagram.protocolType == DDPConstants.protocolNBP
                && datagram.destinationSocket == NBPConstants.nisSocket
            let isForUs = datagram.destinationNode == slsAddr.node
                || datagram.destinationNode == 0xFF
                || isNBPLookupForLocalNet
            guard isForUs else { return }
            let isOwnEcho = datagram.sourceNode == slsAddr.node
                && (datagram.sourceNet == slsAddr.network || datagram.sourceNet == 0)
            if isOwnEcho { return }

            if datagram.protocolType == DDPConstants.protocolNBP,
               datagram.destinationSocket == NBPConstants.nisSocket {
                await handleStandaloneNBP(datagram, slsAddress: slsAddr)
                return
            }
            if datagram.destinationSocket != slsAddr.socket {
                _ = mux.route(datagram)
                return
            }
        }

        guard datagram.protocolType == PAPConstants.ddpProtocolType else { return }
        guard let header = PAPATPHeader.parse(datagram.payload) else { return }
        guard header.isRequest, let function = header.papFunction else { return }

        let requester = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        switch function {
        case .sendStatus:
            guard header.userByte0 == 0 else { return }
            let reply = PAPWire.buildStatus(transactionID: header.transactionID, status: currentStatus)
            await sendSLSPacket(reply, to: requester, replyingTo: datagram.linkSource)

        case .openConn:
            guard let openReq = PAPWire.parseOpenConn(header) else { return }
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

    private func handleStandaloneNBP(_ datagram: AppleTalkDatagram, slsAddress: AppleTalkAddress) async {
        // Accept both local NBP LkUp (function 2) and router-forwarded NBP FwdReq (function 4,
        // e.g. from a remote AURP exterior router targeting our local network's NIS).
        var payload = datagram.payload
        guard !payload.isEmpty else { return }
        let nbpFunc = payload[payload.startIndex] >> 4
        let isForwarded = (nbpFunc == NBPConstants.fwdReq)
        if isForwarded {
            var normalized = Data(payload)
            normalized[0] = (NBPConstants.lookup << 4) | (normalized[0] & 0x0F)
            payload = normalized
        }
        guard let (id, req) = NBPParser.parseLookupRequest(payload) else { return }
        let name = NBPNameMatcher.fitted(configuration.printerName)
        let zoneMatches: Bool
        if isForwarded && (configuration.zone.isEmpty || configuration.zone == "*") {
            // Inside AppleTalk Ch. 7: the forwarding router already resolved the zone to our network.
            zoneMatches = true
        } else {
            zoneMatches = AppleTalkNameCodec.matchesNBPZone(
                pattern: req.zone,
                entityZone: configuration.zone,
                localZone: learnedLocalZone
            )
        }
        let matchingTypes = configuration.allAdvertisedNBPTypes.filter {
            AppleTalkNameCodec.matchesNBPField(pattern: req.type, value: $0)
        }
        guard AppleTalkNameCodec.matchesNBPField(pattern: req.object, value: name),
              !matchingTypes.isEmpty,
              zoneMatches else {
            return
        }
        let tuples = matchingTypes.map { matchedType in
            NBPTuple(
                network: slsAddress.network,
                node: slsAddress.node,
                socket: slsAddress.socket,
                object: name,
                type: matchedType,
                zone: "*"
            )
        }
        let reply = NBPBuilder.lookupReplyPacket(id: id, tuples: tuples)
        let requester: AppleTalkAddress
        if req.node != 0 || req.socket != 0 {
            requester = AppleTalkAddress(network: req.network, node: req.node, socket: req.socket)
        } else {
            requester = AppleTalkAddress(network: datagram.sourceNet, node: datagram.sourceNode, socket: datagram.sourceSocket)
        }
        let isDirectLocalRequester = (requester.network == datagram.sourceNet || requester.network == 0)
            && requester.node == datagram.sourceNode
        if let local = slsIO as? LocalAppleTalkService,
           isDirectLocalRequester,
           let mac = datagram.linkSource {
            try? await local.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply,
                replyingTo: mac
            )
        } else {
            try? await slsIO?.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply
            )
        }
    }

    // MARK: - Arbitration & Connection Establishment

    private func handleOpenConn(_ candidate: PAPArbitrationCandidate) async {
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
            await acceptCandidate(winner)
        }
    }

    private func completeArbitration() async {
        arbitrationTask = nil
        let winners = arbitration.finishArbitration()
        for winner in winners {
            await acceptCandidate(winner)
        }
    }

    private func acceptCandidate(_ candidate: PAPArbitrationCandidate) async {
        guard isRunning else {
            await sendOpenConnReply(to: candidate, serverSocket: 0, result: .printerBusy)
            return
        }

        let allocated: (socket: UInt8, io: AppleTalkDatagramIO)?
        switch mode {
        case .node(let node):
            if let sock = try? await node.openSocket() {
                allocated = (sock.number, sock)
            } else {
                allocated = nil
            }
        case .standalone:
            if let mux = standaloneMux, let slsSock = slsAddress?.socket {
                allocated = mux.openDynamicSocket(excluding: slsSock)
            } else {
                allocated = nil
            }
        case .multiplexed(_, let slsAddr, let sharedMux):
            allocated = sharedMux.openDynamicSocket(excluding: slsAddr.socket)
        }

        guard let (rsSocket, connIO) = allocated else {
            arbitration.jobCompleted()
            await sendOpenConnReply(to: candidate, serverSocket: 0, result: .printerBusy)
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
        await conn.start()

        // Send OpenConnReply(NoError, Rs, serverFlowQuantum, status)
        await sendOpenConnReply(to: candidate, serverSocket: rsSocket, result: .noError)

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runJob(jobID: jobID, connection: conn, sourceAddress: workstationPeer)
        }
        activeJobTasks[jobID] = task
    }

    private func sendOpenConnReply(
        to candidate: PAPArbitrationCandidate,
        serverSocket: UInt8,
        result: PAPResultCode
    ) async {
        let reply = PAPWire.buildOpenConnReply(
            transactionID: candidate.transactionID,
            connID: candidate.request.connID,
            serverSocket: serverSocket,
            flowQuantum: configuration.flowQuantum,
            result: result,
            status: currentStatus
        )
        await sendSLSPacket(reply, to: candidate.requester, replyingTo: candidate.linkSource)
    }

    private func sendSLSPacket(_ payload: Data, to destination: AppleTalkAddress, replyingTo mac: [UInt8]?) async {
        guard let io = slsIO, let slsSock = slsAddress?.socket else { return }
        if let direct = io as? any AppleTalkDirectReplying, mac != nil {
            try? await direct.sendDDPReplies(
                destination: destination,
                protocolType: PAPConstants.ddpProtocolType,
                payloads: [payload],
                replyingTo: mac
            )
        } else if let local = io as? LocalAppleTalkService, let mac {
            try? await local.sendDDP(
                destination: destination,
                sourceSocket: slsSock,
                protocolType: PAPConstants.ddpProtocolType,
                payload: payload,
                replyingTo: mac
            )
        } else {
            try? await io.sendDDP(
                destination: destination,
                sourceSocket: slsSock,
                protocolType: PAPConstants.ddpProtocolType,
                payload: payload
            )
        }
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
        // Per Inside AppleTalk Ch. 14 p. 14-12, PostScript DSC 2.0 queries apply only to LaserWriter.
        let handleDSCQueries = configuration.printerType.supportsPostScriptDSCQueries

        do {
            while !Task.isCancelled && !receivedEOF {
                let result = try await connection.read()
                if !result.data.isEmpty {
                    accumulated.append(result.data)
                }
                receivedEOF = result.eof

                // Handle interactive pre-job query (e.g. rUaSpooler) sent without PAP EOF
                if handleDSCQueries,
                   !receivedEOF,
                   !accumulated.isEmpty,
                   !startsWithQueryHeader(accumulated),
                   queryResponder.hasCompleteQueryBlock(accumulated),
                   queryResponder.isQueryDocument(accumulated) {
                    let reply = queryResponder.respond(to: accumulated)
                    if !reply.isEmpty {
                        try await connection.writeAll(reply, eof: false)
                    }
                    accumulated.removeAll(keepingCapacity: true)
                    answeredInteractiveQuery = true
                }
            }

            if handleDSCQueries && !accumulated.isEmpty && queryResponder.isQueryDocument(accumulated) {
                let reply = queryResponder.respond(to: accumulated)
                try await connection.writeAll(reply, eof: true)
                await connection.waitForPeerClose(timeout: .milliseconds(500))
            } else if !accumulated.isEmpty {
                // Standard print job: signal EOF back to workstation so it closes cleanly
                try? await connection.write(Data(), eof: true)
                await connection.waitForPeerClose(timeout: .milliseconds(500))

                let metadata = handleDSCQueries ? PostScriptMetadata.parse(accumulated) : PostScriptMetadata()
                let job = PAPReceivedJob(
                    id: jobID,
                    data: accumulated,
                    metadata: metadata,
                    sourceAddress: sourceAddress,
                    receivedAt: Date(),
                    printerType: configuration.printerType,
                    printerName: configuration.printerName
                )
                if let handler = onJobReceived {
                    await handler(job)
                }
            } else if answeredInteractiveQuery || receivedEOF {
                // Clean empty EOF after interactive query or empty job
                try? await connection.write(Data(), eof: true)
                await connection.waitForPeerClose(timeout: .milliseconds(300))
            }
        } catch PAPError.connectionClosed {
            // Peer closed after completing transfer (or aborted)
            if !accumulated.isEmpty && (!handleDSCQueries || !queryResponder.isQueryDocument(accumulated)) && receivedEOF {
                let metadata = handleDSCQueries ? PostScriptMetadata.parse(accumulated) : PostScriptMetadata()
                let job = PAPReceivedJob(
                    id: jobID,
                    data: accumulated,
                    metadata: metadata,
                    sourceAddress: sourceAddress,
                    receivedAt: Date(),
                    printerType: configuration.printerType,
                    printerName: configuration.printerName
                )
                if let handler = onJobReceived {
                    await handler(job)
                }
            }
        } catch {
            papServerLogger.debug("PAPServer job \(jobID) ended with error: \(error)")
        }

        await connection.close()
        finishJob(jobID: jobID)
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
}
