// ADSPListener.swift
// AppleTalkCore
//
// Async/await ADSP connection listener bound to an `AppleTalkNode` socket or
// `AppleTalkDatagramIO`, implementing *Inside AppleTalk, Second Edition* (1990),
// Chapter 12 ("Connections", pp. 12-4–12-6; "Connection-opening dialog",
// pp. 12-24–12-27; "Error recovery in the connection-opening dialog",
// pp. 12-30–12-34; "Connection-listening sockets and servers", pp. 12-35–12-36;
// "Connection-opening filters", pp. 12-36–12-38).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging

private let adspListenerLogger = Logger(label: "com.codebutler.aftertalk.adsp.listener")

/// Lookup key uniquely identifying an established or opening remote connection end on
/// this listening socket (`(RemAddr, RemConnID)`; "Connection identifiers", p. 12-6).
private struct ADSPPairKey: Hashable, Sendable {
    let remoteAddress: AppleTalkAddress
    let remoteConnID: UInt16
}

/// Pending ``ADSPListener/accept()`` waiter.
private struct ADSPAcceptWaiter {
    let id: UUID
    let continuation: CheckedContinuation<ADSPConnection, any Error>
}

/// Passive ADSP connection-listening socket implementing *Inside AppleTalk, Second Edition*,
/// Chapter 12 ("Connection states", p. 12-5; "Connection identifiers", p. 12-6;
/// "Connection-listening sockets and servers", pp. 12-35–12-36; "Connection-opening filters",
/// pp. 12-36–12-38).
///
/// Binds an AppleTalk socket on an ``AppleTalkNode`` (optionally advertising an NBP name)
/// or any ``AppleTalkDatagramIO``, runs the passive 3-way handshake (`OpenReq 0x81` →
/// `OpenReqAck 0x83` → `OpenAck 0x82`; Fig. 12-8 p. 12-25), replies with `OpenDenial (0x84)`
/// on incompatible version, filter rejection, duplicate socket-pair open, or capacity
/// exhaustion (Figs. 12-10, 12-18), and multiplexes all accepted ``ADSPConnection`` ends
/// sharing the listening socket (p. 12-5).
public actor ADSPListener {
    /// Optional receiver-side connection-opening filter ("Connection-opening filters",
    /// p. 12-36, Fig. 12-18 p. 12-37). Returning `false` sends `Open Connection Denial (0x84)`.
    public typealias OpenFilter = @Sendable (AppleTalkAddress, ADSPPacket) -> Bool

    // MARK: Public Identity

    /// AppleTalk socket number on which this listener receives DDP type 7 datagrams.
    public nonisolated let localSocket: UInt8

    /// Full local AppleTalk internet socket address, if known (e.g., bound `AppleTalkSocket`).
    public nonisolated var localAddress: AppleTalkAddress? {
        (io as? any AppleTalkBoundSocketIO)?.boundAddress
    }

    /// Default configuration applied to accepted connections.
    public nonisolated let configuration: ADSPConfiguration

    // MARK: Internal State

    private let io: any AppleTalkDatagramIO
    private let ownsIO: Bool
    private let maxConnections: Int
    private let maxPendingAccepts: Int
    /// Connections from one node, so that it cannot keep the others out. A Mac needs one, or one for each program.
    private let maxConnectionsPerNode: Int
    private let openFilter: OpenFilter?

    private var isClosed = false
    private var readerTask: Task<Void, Never>?
    private var connIDAllocator = ADSPConnIDAllocator()

    private var connectionsByPair: [ADSPPairKey: ADSPConnection] = [:]
    /// Received packets of each connection. Every connection handles its own, in order, because
    /// that may wait for a reply to be sent and must not hold up the others.
    private var inboxes: [UInt16: AsyncStream<ADSPPacket>.Continuation] = [:]
    /// Packets one connection may have waiting; ADSP retransmits what is dropped beyond it.
    private static let maxInboxPackets = 256
    private var denialsInFlight = 0
    private static let maxDenialsInFlight = 32
    private var connectionsByLocalID: [UInt16: ADSPConnection] = [:]
    private var connectionsByRemoteAddress: [AppleTalkAddress: UInt16] = [:]
    /// The latest Open Connection Request of each station whose earlier connection is being probed
    /// (see `replaceIfDead`).
    private var waitingOpenRequests: [AppleTalkAddress: ADSPPacket] = [:]
    /// Local ConnIDs currently completing the passive 3-way open handshake before entering
    /// `acceptedQueue`; counted together with `acceptedQueue` against `maxPendingAccepts`.
    private var openingLocalIDs: Set<UInt16> = []
    private var acceptedQueue: [ADSPConnection] = []
    private var acceptWaiters: [ADSPAcceptWaiter] = []

    /// Number of currently opening or open connections multiplexed on this listening socket.
    public var activeConnectionCount: Int { connectionsByLocalID.count }

    /// Number of connections currently in the unaccepted backlog (handshaking + queued for ``accept()``).
    public var pendingAcceptCount: Int { openingLocalIDs.count + acceptedQueue.count }

    // MARK: - Factory Constructors

    /// Bind an ADSP listener on a socket allocated from `node`, optionally registering
    /// an NBP entity name on that socket.
    public static func listen(
        on node: AppleTalkNode,
        socket: UInt8? = nil,
        nbpName: (object: String, type: String, zone: String)? = nil,
        configuration: ADSPConfiguration = .standard,
        maxConnections: Int = 64,
        maxPendingAccepts: Int? = nil,
        maxConnectionsPerNode: Int? = nil,
        openFilter: OpenFilter? = nil
    ) async throws -> ADSPListener {
        let boundSocket = try await node.openSocket(socket)
        if let nbpName {
            do {
                try boundSocket.registerNBPName(
                    object: nbpName.object,
                    type: nbpName.type,
                    zone: nbpName.zone
                )
            } catch {
                await boundSocket.close()
                throw error
            }
        }
        let maxConns = max(1, maxConnections)
        let listener = ADSPListener(
            io: boundSocket,
            localSocket: boundSocket.number,
            ownsIO: true,
            configuration: configuration,
            maxConnections: maxConns,
            maxPendingAccepts: max(1, min(maxConns, maxPendingAccepts ?? maxConns)),
            maxConnectionsPerNode: max(1, maxConnectionsPerNode ?? max(4, maxConns / 4)),
            openFilter: openFilter
        )
        await listener.start()
        return listener
    }

    /// Bind an ADSP listener on an already-bound ``AppleTalkBoundSocketIO``.
    public static func listen(
        on io: any AppleTalkBoundSocketIO,
        configuration: ADSPConfiguration = .standard,
        maxConnections: Int = 64,
        maxPendingAccepts: Int? = nil,
        maxConnectionsPerNode: Int? = nil,
        ownsIO: Bool = false,
        openFilter: OpenFilter? = nil
    ) async -> ADSPListener {
        let maxConns = max(1, maxConnections)
        let listener = ADSPListener(
            io: io,
            localSocket: io.boundAddress.socket,
            ownsIO: ownsIO,
            configuration: configuration,
            maxConnections: maxConns,
            maxPendingAccepts: max(1, min(maxConns, maxPendingAccepts ?? maxConns)),
            maxConnectionsPerNode: max(1, maxConnectionsPerNode ?? max(4, maxConns / 4)),
            openFilter: openFilter
        )
        await listener.start()
        return listener
    }

    /// Bind an ADSP listener on an arbitrary ``AppleTalkDatagramIO``.
    public static func listen(
        on io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        configuration: ADSPConfiguration = .standard,
        maxConnections: Int = 64,
        maxPendingAccepts: Int? = nil,
        maxConnectionsPerNode: Int? = nil,
        ownsIO: Bool = false,
        openFilter: OpenFilter? = nil
    ) async -> ADSPListener {
        let maxConns = max(1, maxConnections)
        let listener = ADSPListener(
            io: io,
            localSocket: localSocket,
            ownsIO: ownsIO,
            configuration: configuration,
            maxConnections: maxConns,
            maxPendingAccepts: max(1, min(maxConns, maxPendingAccepts ?? maxConns)),
            maxConnectionsPerNode: max(1, maxConnectionsPerNode ?? max(4, maxConns / 4)),
            openFilter: openFilter
        )
        await listener.start()
        return listener
    }

    private init(
        io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        ownsIO: Bool,
        configuration: ADSPConfiguration,
        maxConnections: Int,
        maxPendingAccepts: Int,
        maxConnectionsPerNode: Int,
        openFilter: OpenFilter?
    ) {
        self.io = io
        self.localSocket = localSocket
        self.ownsIO = ownsIO
        self.configuration = configuration
        self.maxConnections = maxConnections
        self.maxPendingAccepts = maxPendingAccepts
        self.maxConnectionsPerNode = maxConnectionsPerNode
        self.openFilter = openFilter
    }

    deinit {
        readerTask?.cancel()
        for inbox in inboxes.values {
            inbox.finish()
        }
    }

    // MARK: - Accepting Connections

    /// Suspend until the next incoming 3-way ADSP handshake completes, then return the
    /// open ``ADSPConnection``.
    ///
    /// - Throws: ``ADSPError/listenerClosed`` if the listener is closed while waiting.
    public func accept() async throws -> ADSPConnection {
        if !acceptedQueue.isEmpty {
            return acceptedQueue.removeFirst()
        }
        if isClosed {
            throw ADSPError.listenerClosed
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if !acceptedQueue.isEmpty {
                    continuation.resume(returning: acceptedQueue.removeFirst())
                } else if isClosed {
                    continuation.resume(throwing: ADSPError.listenerClosed)
                } else {
                    acceptWaiters.append(ADSPAcceptWaiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelAcceptWaiter(id: waiterID) }
        }
    }

    /// Demand-driven `AsyncStream` yielding each accepted, open ``ADSPConnection`` until
    /// ``close()`` is called. Invokes ``accept()`` only when the consumer awaits the next
    /// connection, preserving `maxPendingAccepts` backlog enforcement.
    public nonisolated var connections: AsyncStream<ADSPConnection> {
        AsyncStream {
            try? await self.accept()
        }
    }

    /// Stop listening, fail pending ``accept()`` waiters with ``ADSPError/listenerClosed``,
    /// tear down all multiplexed connections, and close the underlying socket if owned.
    public func close() async {
        guard !isClosed else { return }
        isClosed = true

        readerTask?.cancel()
        readerTask = nil

        let waiters = acceptWaiters
        acceptWaiters.removeAll()
        for w in waiters {
            w.continuation.resume(throwing: ADSPError.listenerClosed)
        }

        let unaccepted = acceptedQueue
        acceptedQueue.removeAll()
        openingLocalIDs.removeAll()

        let active = Array(connectionsByLocalID.values)
        for inbox in inboxes.values {
            inbox.finish()
        }
        inboxes.removeAll()
        connectionsByPair.removeAll()
        connectionsByLocalID.removeAll()
        connectionsByRemoteAddress.removeAll()

        for conn in unaccepted {
            await conn.close(abort: true)
        }
        for conn in active {
            await conn.close(abort: true)
        }

        if ownsIO {
            await io.close()
        }
    }

    // MARK: - Internal Read Loop & Demultiplexing

    /// Start the background DDP type 7 reader loop feeding `handleIncomingPacket(_:from:)`.
    private func start() {
        guard readerTask == nil else { return }
        let io = self.io
        let expectedSocket = self.localSocket
        readerTask = Task { [weak self] in
            while !Task.isCancelled {
                let datagram: AppleTalkDatagram?
                do {
                    datagram = try await io.readDDP()
                } catch {
                    if let self {
                        await self.close()
                    }
                    return
                }
                guard let datagram else { continue }
                // Require destination socket match so shared/raw AppleTalkDatagramIO
                // implementations cannot leak traffic for other sockets into this listener.
                guard datagram.destinationSocket == expectedSocket else { continue }
                guard datagram.protocolType == ADSPConstants.ddpType else { continue }
                guard let packet = try? ADSPWire.decode(datagram.payload) else { continue }
                let source = AppleTalkAddress(
                    network: datagram.sourceNet,
                    node: datagram.sourceNode,
                    socket: datagram.sourceSocket
                )
                guard let self else { return }
                await self.handleIncomingPacket(packet, from: source)
            }
        }
    }

    /// Demultiplex an incoming ADSP packet to an existing connection end or initiate a new
    /// passive open handshake for a fresh `OpenReq (0x81)`.
    private func handleIncomingPacket(_ packet: ADSPPacket, from source: AppleTalkAddress) {
        guard !isClosed else { return }

        let pairKey = ADSPPairKey(remoteAddress: source, remoteConnID: packet.header.sourceConnID)

        // 1. Route packets (including retransmitted OpenReq per Fig. 12-12 p. 12-30 & p. 12-36)
        //    to an existing connection matching (sourceAddress, sourceConnID).
        if let existing = connectionsByPair[pairKey] {
            inboxes[existing.localConnID]?.yield(packet)
            return
        }

        // 2. OpenDenial (0x84) carries Source ConnID = 0 (table p. 12-28); route by Destination ConnID.
        if case .open(let params) = packet.body,
           packet.header.descriptor.controlCode == .openDenial {
            // Only the station this connection is with may refuse it.
            if connectionsByRemoteAddress[source] == params.destinationConnID {
                inboxes[params.destinationConnID]?.yield(packet)
            }
            return
        }

        // 3. Only Open Connection Request (0x81) can establish a new passive connection end.
        guard case .open(let params) = packet.body,
              packet.header.descriptor.controlCode == .openRequest else {
            return
        }

        let remoteConnID = packet.header.sourceConnID
        guard remoteConnID != ADSPConstants.unknownConnID else {
            return
        }

        // Reject incompatible ADSP protocol versions with OpenDenial (p. 12-28).
        guard params.version == ADSPConstants.protocolVersion else {
            sendDenial(to: source, destinationConnID: remoteConnID)
            return
        }

        // Apply optional receiver-side connection-opening filter (Fig. 12-18, pp. 12-36–12-37).
        if let filter = openFilter, !filter(source, packet) {
            sendDenial(to: source, destinationConnID: remoteConnID)
            return
        }

        // Per "Connection states" (p. 12-5), at most one open connection may exist between
        // a given pair of sockets at a time (a single listening socket can host multiple
        // connections only when their remote sockets differ).
        if let existingLocalID = connectionsByRemoteAddress[source],
           let existing = connectionsByLocalID[existingLocalID] {
            replaceIfDead(existing, with: packet, from: source)
            return
        }

        // Enforce both total connection capacity and unaccepted backlog bound (`maxPendingAccepts`,
        // counting both handshaking connections and queued unaccepted connections), denying
        // excess Open Requests with OpenDenial (0x84) (Fig. 12-10 p. 12-27; p. 12-6).
        let pendingCount = openingLocalIDs.count + acceptedQueue.count
        let fromSameNode = connectionsByRemoteAddress.keys.count { $0.network == source.network && $0.node == source.node }
        guard connectionsByLocalID.count < maxConnections, fromSameNode < maxConnectionsPerNode,
              pendingCount < maxPendingAccepts,
              let localConnID = connIDAllocator.allocate(avoiding: Set(connectionsByLocalID.keys)) else {
            sendDenial(to: source, destinationConnID: remoteConnID)
            return
        }

        startConnection(localConnID: localConnID, pairKey: pairKey, request: packet, from: source)
    }

    /// Creates the connection end for an Open Connection Request, and answers it.
    private func startConnection(
        localConnID: UInt16, pairKey: ADSPPairKey, request: ADSPPacket, from source: AppleTalkAddress
    ) {
        let io = self.io
        let socketNum = self.localSocket
        let conn = ADSPConnection(
            localConnID: localConnID,
            transport: .multiplexed(
                localSocket: socketNum,
                localAddress: self.localAddress,
                sendPacket: { destination, payload in
                    try await io.sendDDP(
                        destination: destination,
                        sourceSocket: socketNum,
                        protocolType: ADSPConstants.ddpType,
                        payload: payload
                    )
                },
                onClosed: { [weak self] in
                    await self?.removeConnection(
                        localConnID: localConnID,
                        pairKey: pairKey
                    )
                }
            ),
            configuration: configuration
        )

        connectionsByPair[pairKey] = conn
        connectionsByLocalID[localConnID] = conn
        connectionsByRemoteAddress[source] = localConnID
        openingLocalIDs.insert(localConnID)

        let (inbox, continuation) = AsyncStream.makeStream(
            of: ADSPPacket.self,
            bufferingPolicy: .bufferingOldest(Self.maxInboxPackets)
        )
        inboxes[localConnID] = continuation

        // Everything that waits for this peer happens in its own tasks, so a slow or unreachable
        // one never blocks the other connections on the listening socket.
        Task { [weak self] in
            guard await conn.startPassiveOpen(request: request, from: source) else {
                await self?.removeConnection(localConnID: localConnID, pairKey: pairKey)
                return
            }
            Task {
                for await packet in inbox {
                    await conn.deliverIncoming(packet: packet, from: source)
                }
            }
            do {
                try await conn.waitUntilOpen()
                await self?.enqueueAcceptedConnection(conn, localConnID: localConnID)
            } catch {
                await conn.close(abort: true)
                await self?.removeConnection(localConnID: localConnID, pairKey: pairKey)
            }
        }
    }

    /// A station opens a second connection from a socket that already has one: most likely it was
    /// restarted and the first one is half open (p. 12-5).
    ///
    /// The old peer is probed first, so a forged request cannot end a live connection. The request
    /// is refused if the peer answers, and accepted if it does not. Meanwhile it gets no reply: a
    /// refusal would be final for the station, while without one it repeats the request.
    private func replaceIfDead(_ existing: ADSPConnection, with request: ADSPPacket, from source: AppleTalkAddress) {
        let isBeingProbed = waitingOpenRequests[source] != nil
        waitingOpenRequests[source] = request
        guard !isBeingProbed else { return }
        Task { [weak self] in
            let isAlive = await existing.isPeerAlive()
            if !isAlive { await existing.close(abort: true) }
            await self?.finishProbe(of: source, isAlive: isAlive)
        }
    }

    private func finishProbe(of source: AppleTalkAddress, isAlive: Bool) {
        guard let request = waitingOpenRequests.removeValue(forKey: source), !isClosed else { return }
        if isAlive {
            sendDenial(to: source, destinationConnID: request.header.sourceConnID)
        } else {
            handleIncomingPacket(request, from: source)
        }
    }

    private func enqueueAcceptedConnection(_ connection: ADSPConnection, localConnID: UInt16) async {
        openingLocalIDs.remove(localConnID)
        guard !isClosed else {
            await connection.close(abort: true)
            return
        }
        if !acceptWaiters.isEmpty {
            let waiter = acceptWaiters.removeFirst()
            waiter.continuation.resume(returning: connection)
        } else {
            acceptedQueue.append(connection)
        }
    }

    private func removeConnection(localConnID: UInt16, pairKey: ADSPPairKey) {
        openingLocalIDs.remove(localConnID)
        inboxes.removeValue(forKey: localConnID)?.finish()
        if let idx = acceptedQueue.firstIndex(where: { $0.localConnID == localConnID }) {
            acceptedQueue.remove(at: idx)
        }
        if connectionsByLocalID[localConnID] != nil {
            connectionsByLocalID.removeValue(forKey: localConnID)
        }
        if connectionsByPair[pairKey] != nil {
            connectionsByPair.removeValue(forKey: pairKey)
        }
        if connectionsByRemoteAddress[pairKey.remoteAddress] == localConnID {
            connectionsByRemoteAddress.removeValue(forKey: pairKey.remoteAddress)
        }
    }

    /// Transmit an Open Connection Denial (`0x84`) carrying `Source ConnID = 0` and
    /// `Destination ConnID = destinationConnID` (Fig. 12-10 p. 12-27, table p. 12-28).
    ///
    /// Sent from its own task so an unreachable station does not hold up the reader. A denial past
    /// the limit is skipped: the station repeats its request.
    private func sendDenial(to destination: AppleTalkAddress, destinationConnID: UInt16) {
        let denial = ADSPPacket.openDenial(destinationConnID: destinationConnID)
        guard denialsInFlight < Self.maxDenialsInFlight,
              let encoded = try? ADSPWire.encode(denial) else { return }
        denialsInFlight += 1
        Task {
            await transmitDenial(encoded, to: destination)
            denialsInFlight -= 1
        }
    }

    private func transmitDenial(_ encoded: Data, to destination: AppleTalkAddress) async {
        do {
            try await io.sendDDP(
                destination: destination,
                sourceSocket: localSocket,
                protocolType: ADSPConstants.ddpType,
                payload: encoded
            )
        } catch {
            adspListenerLogger.debug("Failed to send ADSP OpenDenial to \(destination): \(error)")
        }
    }

    private func cancelAcceptWaiter(id: UUID) {
        if let idx = acceptWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = acceptWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }
}
