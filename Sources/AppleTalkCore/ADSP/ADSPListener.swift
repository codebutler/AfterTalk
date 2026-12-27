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
    public nonisolated let localAddress: AppleTalkAddress?

    /// Default configuration applied to accepted connections.
    public nonisolated let configuration: ADSPConfiguration

    // MARK: Internal State

    private let io: any AppleTalkDatagramIO
    private let ownsIO: Bool
    private let maxConnections: Int
    private let maxPendingAccepts: Int
    private let openFilter: OpenFilter?

    private var isClosed = false
    private var readerTask: Task<Void, Never>?
    private var connIDAllocator = ADSPConnIDAllocator()

    private var connectionsByPair: [ADSPPairKey: ADSPConnection] = [:]
    private var connectionsByLocalID: [UInt16: ADSPConnection] = [:]
    private var connectionsByRemoteAddress: [AppleTalkAddress: UInt16] = [:]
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
            localAddress: boundSocket.address,
            ownsIO: true,
            configuration: configuration,
            maxConnections: maxConns,
            maxPendingAccepts: max(1, min(maxConns, maxPendingAccepts ?? maxConns)),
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
        ownsIO: Bool = false,
        openFilter: OpenFilter? = nil
    ) async -> ADSPListener {
        let maxConns = max(1, maxConnections)
        let listener = ADSPListener(
            io: io,
            localSocket: io.boundAddress.socket,
            localAddress: io.boundAddress,
            ownsIO: ownsIO,
            configuration: configuration,
            maxConnections: maxConns,
            maxPendingAccepts: max(1, min(maxConns, maxPendingAccepts ?? maxConns)),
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
        ownsIO: Bool = false,
        openFilter: OpenFilter? = nil
    ) async -> ADSPListener {
        let maxConns = max(1, maxConnections)
        let listener = ADSPListener(
            io: io,
            localSocket: localSocket,
            localAddress: nil,
            ownsIO: ownsIO,
            configuration: configuration,
            maxConnections: maxConns,
            maxPendingAccepts: max(1, min(maxConns, maxPendingAccepts ?? maxConns)),
            openFilter: openFilter
        )
        await listener.start()
        return listener
    }

    private init(
        io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        localAddress: AppleTalkAddress?,
        ownsIO: Bool,
        configuration: ADSPConfiguration,
        maxConnections: Int,
        maxPendingAccepts: Int,
        openFilter: OpenFilter?
    ) {
        self.io = io
        self.localSocket = localSocket
        self.localAddress = localAddress
        self.ownsIO = ownsIO
        self.configuration = configuration
        self.maxConnections = maxConnections
        self.maxPendingAccepts = maxPendingAccepts
        self.openFilter = openFilter
    }

    deinit {
        readerTask?.cancel()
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
    private func handleIncomingPacket(_ packet: ADSPPacket, from source: AppleTalkAddress) async {
        guard !isClosed else { return }

        let pairKey = ADSPPairKey(remoteAddress: source, remoteConnID: packet.header.sourceConnID)

        // 1. Route packets (including retransmitted OpenReq per Fig. 12-12 p. 12-30 & p. 12-36)
        //    to an existing connection matching (sourceAddress, sourceConnID).
        if let existing = connectionsByPair[pairKey] {
            await existing.deliverIncoming(packet: packet, from: source)
            return
        }

        // 2. OpenDenial (0x84) carries Source ConnID = 0 (table p. 12-28); route by Destination ConnID.
        if case .open(let params) = packet.body,
           packet.header.descriptor.controlCode == .openDenial {
            if let existing = connectionsByLocalID[params.destinationConnID] {
                await existing.deliverIncoming(packet: packet, from: source)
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
            await sendDenial(to: source, destinationConnID: remoteConnID)
            return
        }

        // Apply optional receiver-side connection-opening filter (Fig. 12-18, pp. 12-36–12-37).
        if let filter = openFilter, !filter(source, packet) {
            await sendDenial(to: source, destinationConnID: remoteConnID)
            return
        }

        // Per "Connection states" (p. 12-5), at most one open connection may exist between
        // a given pair of sockets at a time (a single listening socket can host multiple
        // connections only when their remote sockets differ).
        if let existingLocalID = connectionsByRemoteAddress[source],
           connectionsByLocalID[existingLocalID] != nil {
            await sendDenial(to: source, destinationConnID: remoteConnID)
            return
        }

        // Enforce both total connection capacity and unaccepted backlog bound (`maxPendingAccepts`,
        // counting both handshaking connections and queued unaccepted connections), denying
        // excess Open Requests with OpenDenial (0x84) (Fig. 12-10 p. 12-27; p. 12-6).
        let pendingCount = openingLocalIDs.count + acceptedQueue.count
        guard connectionsByLocalID.count < maxConnections,
              pendingCount < maxPendingAccepts,
              let localConnID = connIDAllocator.allocate(avoiding: Set(connectionsByLocalID.keys)) else {
            await sendDenial(to: source, destinationConnID: remoteConnID)
            return
        }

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

        let accepted = await conn.startPassiveOpen(request: packet, from: source)
        guard accepted else {
            removeConnection(localConnID: localConnID, pairKey: pairKey)
            return
        }

        // Await completion of the 3-way handshake asynchronously so a slow/dropped peer
        // never blocks acceptance of other connections on the listening socket.
        Task { [weak self] in
            do {
                try await conn.waitUntilOpen()
                await self?.enqueueAcceptedConnection(conn, localConnID: localConnID)
            } catch {
                await conn.close(abort: true)
                await self?.removeConnection(localConnID: localConnID, pairKey: pairKey)
            }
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
    private func sendDenial(to destination: AppleTalkAddress, destinationConnID: UInt16) async {
        let denial = ADSPPacket.openDenial(destinationConnID: destinationConnID)
        guard let encoded = try? ADSPWire.encode(denial) else { return }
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
