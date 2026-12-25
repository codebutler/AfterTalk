// ADSPListener.swift
// AppleTalkCore
//
// Async/await ADSP connection listener bound to an `AppleTalkNode` socket or
// `AppleTalkDatagramIO`. Handles Open Connection Requests (`OpenReq` ->
// `OpenReqAck` -> `OpenAck` 3-way handshake, or `OpenDenial`), multiplexes
// connections on the listening socket, and yields accepted `ADSPConnection`s.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging

private let adspListenerLogger = Logger(label: "com.codebutler.aftertalk.adsp.listener")

private struct ADSPPairKey: Hashable, Sendable {
    let remoteAddress: AppleTalkAddress
    let remoteConnID: UInt16
}

private struct ADSPAcceptWaiter {
    let id: UUID
    let continuation: CheckedContinuation<ADSPConnection, Error>
}

/// Passive ADSP connection listener (Inside AppleTalk Ch. 12 pp. 12-5 – 12-6, 12-22 – 12-38).
///
/// Binds an AppleTalk socket (on an `AppleTalkNode` or any `AppleTalkDatagramIO`),
/// completes the 3-way ADSP open handshake for incoming `Open Connection Request`
/// packets (sending `Open Connection Denial` when rejected or at capacity), and
/// demultiplexes packets for all accepted connections sharing the socket.
public actor ADSPListener {
    /// Optional predicate invoked on incoming `OpenReq` packets; returning `false`
    /// sends an `Open Connection Denial (0x84)` to the requester.
    public typealias OpenFilter = @Sendable (AppleTalkAddress, ADSPPacket) -> Bool

    // MARK: Public Identity

    public nonisolated let localSocket: UInt8
    public nonisolated let localAddress: AppleTalkAddress?
    public nonisolated let configuration: ADSPConfiguration

    // MARK: Internal State

    private let io: any AppleTalkDatagramIO
    private let ownsIO: Bool
    private let maxConnections: Int
    private let openFilter: OpenFilter?

    private var isClosed = false
    private var readerTask: Task<Void, Never>?
    private var connIDAllocator = ADSPConnIDAllocator()

    private var connectionsByPair: [ADSPPairKey: ADSPConnection] = [:]
    private var connectionsByLocalID: [UInt16: ADSPConnection] = [:]
    private var connectionsByRemoteAddress: [AppleTalkAddress: UInt16] = [:]
    private var acceptedQueue: [ADSPConnection] = []
    private var acceptWaiters: [ADSPAcceptWaiter] = []

    /// Number of currently active or opening connections hosted by this listener.
    public var activeConnectionCount: Int { connectionsByLocalID.count }

    // MARK: - Factory Constructors

    /// Bind an ADSP listener on a socket allocated from `node`, optionally registering
    /// an NBP name on that socket.
    public static func listen(
        on node: AppleTalkNode,
        socket: UInt8? = nil,
        nbpName: (object: String, type: String, zone: String)? = nil,
        configuration: ADSPConfiguration = .standard,
        maxConnections: Int = 64,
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
        let listener = ADSPListener(
            io: boundSocket,
            localSocket: boundSocket.number,
            localAddress: boundSocket.address,
            ownsIO: true,
            configuration: configuration,
            maxConnections: max(1, maxConnections),
            openFilter: openFilter
        )
        await listener.start()
        return listener
    }

    /// Bind an ADSP listener on an already-bound `AppleTalkBoundSocketIO`.
    public static func listen(
        on io: any AppleTalkBoundSocketIO,
        configuration: ADSPConfiguration = .standard,
        maxConnections: Int = 64,
        ownsIO: Bool = false,
        openFilter: OpenFilter? = nil
    ) async -> ADSPListener {
        let listener = ADSPListener(
            io: io,
            localSocket: io.boundAddress.socket,
            localAddress: io.boundAddress,
            ownsIO: ownsIO,
            configuration: configuration,
            maxConnections: max(1, maxConnections),
            openFilter: openFilter
        )
        await listener.start()
        return listener
    }

    /// Bind an ADSP listener on an arbitrary `AppleTalkDatagramIO`.
    public static func listen(
        on io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        configuration: ADSPConfiguration = .standard,
        maxConnections: Int = 64,
        ownsIO: Bool = false,
        openFilter: OpenFilter? = nil
    ) async -> ADSPListener {
        let listener = ADSPListener(
            io: io,
            localSocket: localSocket,
            localAddress: nil,
            ownsIO: ownsIO,
            configuration: configuration,
            maxConnections: max(1, maxConnections),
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
        openFilter: OpenFilter?
    ) {
        self.io = io
        self.localSocket = localSocket
        self.localAddress = localAddress
        self.ownsIO = ownsIO
        self.configuration = configuration
        self.maxConnections = maxConnections
        self.openFilter = openFilter
    }

    deinit {
        readerTask?.cancel()
    }

    // MARK: - Accepting Connections

    /// Wait for and return the next accepted, fully open `ADSPConnection`.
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

    /// Async stream yielding each accepted, open `ADSPConnection` until the listener closes.
    public nonisolated var connections: AsyncStream<ADSPConnection> {
        AsyncStream { continuation in
            let task = Task {
                while let conn = try? await self.accept() {
                    continuation.yield(conn)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Stop listening, reject pending `accept()` calls, and tear down multiplexed connections.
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

    private func start() {
        guard readerTask == nil else { return }
        let io = self.io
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

    private func handleIncomingPacket(_ packet: ADSPPacket, from source: AppleTalkAddress) async {
        guard !isClosed else { return }

        let pairKey = ADSPPairKey(remoteAddress: source, remoteConnID: packet.header.sourceConnID)

        // 1. Route directly to an existing connection matching (sourceAddr, sourceConnID).
        if let existing = connectionsByPair[pairKey] {
            await existing.deliverIncoming(packet: packet, from: source)
            return
        }

        // 2. OpenDenial has sourceConnID == 0; route by destinationConnID.
        if case .open(let params) = packet.body,
           packet.header.descriptor.controlCode == .openDenial {
            if let existing = connectionsByLocalID[params.destinationConnID] {
                await existing.deliverIncoming(packet: packet, from: source)
            }
            return
        }

        // 3. New incoming Open Connection Request (0x81).
        guard case .open(let params) = packet.body,
              packet.header.descriptor.controlCode == .openRequest else {
            return
        }

        let remoteConnID = packet.header.sourceConnID
        guard remoteConnID != ADSPConstants.unknownConnID else {
            return
        }

        // Version check (Ch. 12 p. 12-28).
        guard params.version == ADSPConstants.protocolVersion else {
            await sendDenial(to: source, destinationConnID: remoteConnID)
            return
        }

        // Optional caller filter.
        if let filter = openFilter, !filter(source, packet) {
            await sendDenial(to: source, destinationConnID: remoteConnID)
            return
        }

        // Only one open connection is permitted between a given pair of sockets (Ch. 12 p. 12-5).
        if let existingLocalID = connectionsByRemoteAddress[source],
           connectionsByLocalID[existingLocalID] != nil {
            await sendDenial(to: source, destinationConnID: remoteConnID)
            return
        }

        // Enforce listener capacity & allocate a unique local ConnID.
        guard connectionsByLocalID.count < maxConnections,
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

        let accepted = await conn.startPassiveOpen(request: packet, from: source)
        guard accepted else {
            removeConnection(localConnID: localConnID, pairKey: pairKey)
            return
        }

        // Complete the 3-way handshake asynchronously so the listener loop never blocks
        // on one slow/stalled peer.
        Task { [weak self] in
            do {
                try await conn.waitUntilOpen()
                await self?.enqueueAcceptedConnection(conn)
            } catch {
                await conn.close(abort: true)
                await self?.removeConnection(localConnID: localConnID, pairKey: pairKey)
            }
        }
    }

    private func enqueueAcceptedConnection(_ connection: ADSPConnection) async {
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
