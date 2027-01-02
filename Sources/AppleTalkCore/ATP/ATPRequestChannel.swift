// ATPRequestChannel.swift
// AppleTalkCore
//
// The asking half of the AppleTalk Transaction Protocol, for a client that has several requests open
// at once on one socket, or whose answers take more than one packet.
//
// - Inside AppleTalk, Second Edition (1990), Chapter 9: AppleTalk Transaction Protocol
//   (retries pp. 9-5 to 9-6, bitmap p. 9-10, the requester's part pp. 9-22 to 9-23)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Sends requests from one socket and gives each answer to the call that waits for it.
///
/// Nothing else may read from the transport meanwhile. The channel does not close it.
public actor ATPRequestChannel {
    /// How often and how long to try.
    public struct Retries: Sendable, Equatable {
        public var interval: Duration
        /// How often the request is sent in all.
        public var attempts: Int

        public init(interval: Duration, attempts: Int) {
            self.interval = interval
            self.attempts = max(1, attempts)
        }
    }

    /// A transaction that waits for its answer (Ch. 9 p. 9-22: transaction control block).
    private struct Pending {
        let server: AppleTalkAddress
        let isExactlyOnce: Bool
        var assembler = ATPResponseAssembler()
        var waiter: CheckedContinuation<ATPResponseAssembler, any Error>?
        var sender: Task<Void, Never>?
    }

    private let io: any AppleTalkDatagramIO
    private let socket: UInt8
    private var pending: [UInt16: Pending] = [:]
    private var transactionIDs = ATPTransactionIDGenerator()
    private var reader: Task<Void, Never>?
    private var isClosed = false

    /// - Parameters:
    ///   - io: A transport that is open, or a bound socket.
    ///   - socket: The socket to send from, where the answers arrive.
    public init(io: any AppleTalkDatagramIO, socket: UInt8) {
        self.io = io
        self.socket = socket
    }

    /// Asks a server and returns the data of its whole answer, of up to 8 packets.
    ///
    /// The request is sent again with the same transaction ID until the answer is complete. A retry asks
    /// only for the packets that are missing. Cancelling the task ends it with `CancellationError`.
    /// - Throws: ``ATPRequesterError/timeout``, or the transport's error if the channel is closed.
    public func request(
        _ payload: Data, userBytes: UInt32, to server: AppleTalkAddress, exactlyOnce: Bool, retries: Retries
    ) async throws -> Data {
        try await response(payload, userBytes: userBytes, to: server, exactlyOnce: exactlyOnce, retries: retries).payload
    }

    /// Includes the first packet's user bytes, for protocols that return a result code there.
    public func response(
        _ payload: Data, userBytes: UInt32, to server: AppleTalkAddress, exactlyOnce: Bool, retries: Retries
    ) async throws -> ATPResponseAssembler {
        guard !isClosed else { throw AppleTalkIOError.deviceClosed }
        startReading()
        var id = transactionIDs.next()
        while pending[id] != nil { id = transactionIDs.next() }
        let transaction = id
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                pending[transaction] = Pending(server: server, isExactlyOnce: exactlyOnce, waiter: waiter)
                pending[transaction]?.sender = Task { [weak self] in
                    for _ in 0..<retries.attempts {
                        await self?.send(transaction, payload, userBytes)
                        do { try await Task.sleep(for: retries.interval) } catch { return }
                    }
                    await self?.finish(transaction, .failure(ATPRequesterError.timeout))
                }
            }
        } onCancel: {
            Task { await self.finish(transaction, .failure(CancellationError())) }
        }
    }

    /// Ends all requests with an error. Later ones fail at once.
    public func close() { close(AppleTalkIOError.deviceClosed) }

    private func close(_ error: any Error) {
        isClosed = true
        reader?.cancel()
        reader = nil
        for id in Array(pending.keys) { finish(id, .failure(error)) }
    }

    private func send(_ id: UInt16, _ payload: Data, _ userBytes: UInt32) async {
        guard let transaction = pending[id] else { return }
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: id, userBytes: userBytes, payload: payload, exactlyOnce: transaction.isExactlyOnce,
            bitmap: transaction.assembler.missingBitmap
        )
        // A request that can't be sent is like one that got lost: the next attempt may work.
        try? await io.sendDDP(
            destination: transaction.server, sourceSocket: socket, protocolType: DDPConstants.protocolATP, payload: packet
        )
    }

    private func finish(_ id: UInt16, _ result: Result<ATPResponseAssembler, any Error>) {
        guard let transaction = pending.removeValue(forKey: id) else { return }
        transaction.sender?.cancel()
        transaction.waiter?.resume(with: result)
    }

    private func startReading() {
        guard reader == nil else { return }
        reader = Task { [weak self, io] in
            while !Task.isCancelled {
                do {
                    if let datagram = try await io.readDDP() {
                        await self?.receive(datagram)
                    } else {
                        // Some transports answer "nothing yet" at once.
                        try await Task.sleep(for: .milliseconds(2))
                    }
                } catch {
                    if !Task.isCancelled { await self?.close(error) }
                    return
                }
            }
        }
    }

    private func receive(_ datagram: AppleTalkDatagram) async {
        guard datagram.protocolType == DDPConstants.protocolATP,
              // 0: the transport did not say.
              datagram.destinationSocket == socket || datagram.destinationSocket == 0,
              let packet = ATPHeader(data: datagram.payload), packet.isResponse,
              var transaction = pending[packet.transactionID],
              // Anyone on the network can send a response: it must come from the socket that was asked.
              // Network 0 means "this network" (Ch. 4 p. 4-7).
              datagram.sourceNode == transaction.server.node, datagram.sourceSocket == transaction.server.socket,
              datagram.sourceNet == transaction.server.network || datagram.sourceNet == 0 || transaction.server.network == 0
        else { return }
        let progress = transaction.assembler.receive(
            sequence: packet.bitmapOrSeq, userBytes: packet.userBytes, data: packet.payload, isEOM: packet.isEndOfMessage
        )
        pending[packet.transactionID] = transaction
        guard progress == .complete else { return }
        finish(packet.transactionID, .success(transaction.assembler))
        if transaction.isExactlyOnce {
            // The server can forget its answer now (Ch. 9 p. 9-23).
            try? await io.sendDDP(
                destination: transaction.server, sourceSocket: socket, protocolType: DDPConstants.protocolATP,
                payload: ATPPacketBuilder.releasePacket(transactionID: packet.transactionID)
            )
        }
    }
}
