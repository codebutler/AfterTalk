// ADSPConnection.swift
// AppleTalkCore
//
// Async/await full-duplex reliable ADSP connection actor built over
// `ADSPStateMachine` and `AppleTalkNode` / `AppleTalkDatagramIO`.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging

private let adspLogger = Logger(label: "com.codebutler.aftertalk.adsp")

/// Transport backing an `ADSPConnection`: either a dedicated `AppleTalkDatagramIO`
/// read directly by the connection, or a multiplexed socket owned by `ADSPListener`.
enum ADSPConnectionTransport: Sendable {
    case ownedIO(
        io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        localAddress: AppleTalkAddress?,
        closeIOOnTeardown: Bool
    )
    case multiplexed(
        localSocket: UInt8,
        localAddress: AppleTalkAddress?,
        sendPacket: @Sendable (AppleTalkAddress, Data) async throws -> Void,
        onClosed: @Sendable () async -> Void
    )

    var localSocket: UInt8 {
        switch self {
        case .ownedIO(_, let sock, _, _), .multiplexed(let sock, _, _, _):
            return sock
        }
    }

    var localAddress: AppleTalkAddress? {
        switch self {
        case .ownedIO(_, _, let addr, _), .multiplexed(_, let addr, _, _):
            return addr
        }
    }
}

/// Helper for picking non-zero ADSP connection IDs (`1...65535`, Ch. 12 p. 12-6).
struct ADSPConnIDAllocator: Sendable {
    private var nextID: UInt16

    init(seed: UInt16 = UInt16.random(in: 1...UInt16.max)) {
        self.nextID = seed == 0 ? 1 : seed
    }

    mutating func allocate(avoiding inUse: Set<UInt16> = []) -> UInt16? {
        var candidate = nextID
        for _ in 0..<Int(UInt16.max) {
            if candidate == 0 { candidate = 1 }
            let next = candidate == UInt16.max ? 1 : candidate &+ 1
            if !inUse.contains(candidate) {
                nextID = next
                return candidate
            }
            candidate = next
        }
        return nil
    }
}

private struct ADSPReceiveWaiter {
    let id: UUID
    let maxBytes: Int
    let continuation: CheckedContinuation<ADSPReceivedData?, Error>
}

private struct ADSPSendSpaceWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, Error>
}

private struct ADSPFlushWaiter {
    let id: UUID
    let targetSeq: UInt32
    let continuation: CheckedContinuation<Void, Error>
}

private struct ADSPPendingAttention {
    let id: UUID
    let message: ADSPAttentionMessage
    let continuation: CheckedContinuation<Void, Error>
}

/// A full-duplex, reliable, ordered, flow-controlled ADSP connection (DDP type 7).
///
/// Supports:
/// - Client dialing via ``connect(to:using:localSocket:addressFilter:configuration:)``
///   and ``connect(to:over:localSocket:addressFilter:configuration:)``
/// - Server-side connections accepted by ``ADSPListener``
/// - Segmented reliable byte stream with EOM markers (`send(_:eom:)`, `receive(maxBytes:)`, `incomingData`)
/// - Out-of-band Attention messages (`sendAttention(code:data:)`, `attentionMessages`)
/// - Forward Reset (`forwardReset()`, `forwardResets`)
/// - Keepalive probes, retransmissions, and clean close (`close(abort:)`)
public actor ADSPConnection {
    // MARK: Public Identity & Streams

    /// Local ADSP connection identifier (`1...65535`).
    public nonisolated let localConnID: UInt16

    /// Local AppleTalk socket number.
    public nonisolated let localSocket: UInt8

    /// Local AppleTalk address if known (e.g., bound `AppleTalkSocket`).
    public nonisolated let localAddress: AppleTalkAddress?

    /// Configuration used by this connection.
    public nonisolated let configuration: ADSPConfiguration

    /// Stream of incoming out-of-band Attention messages.
    /// Finishes when the connection closes.
    public nonisolated let attentionMessages: AsyncStream<ADSPAttentionMessage>

    /// Stream yielding whenever the remote peer issues a valid Forward Reset
    /// (indicating unread receive data was discarded).
    public nonisolated let forwardResets: AsyncStream<Void>

    /// Current connection lifecycle state.
    public var state: ADSPConnectionState { stateMachine.state }

    /// Remote peer's AppleTalk address (populated once opening/open).
    public var remoteAddress: AppleTalkAddress? { stateMachine.remoteAddress }

    /// Remote peer's ADSP connection ID (populated once established).
    public var remoteConnID: UInt16 { stateMachine.remoteConnID }

    // MARK: Internal State

    private var stateMachine: ADSPStateMachine
    private let transport: ADSPConnectionTransport
    private let attentionContinuation: AsyncStream<ADSPAttentionMessage>.Continuation
    private let forwardResetContinuation: AsyncStream<Void>.Continuation

    private var readerTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?

    private var openDeadline: ContinuousClock.Instant?
    private var retransmitDeadline: ContinuousClock.Instant?
    private var probeDeadline: ContinuousClock.Instant?
    private var attentionDeadline: ContinuousClock.Instant?
    private var forwardResetDeadline: ContinuousClock.Instant?
    private var closeDrainDeadline: ContinuousClock.Instant?
    private var scheduledWakeup: ContinuousClock.Instant?

    private var openWaiters: [CheckedContinuation<Void, Error>] = []
    private var receiveWaiters: [ADSPReceiveWaiter] = []
    private var sendSpaceWaiters: [ADSPSendSpaceWaiter] = []
    private var flushWaiters: [ADSPFlushWaiter] = []
    private var inFlightAttentionWaiter: CheckedContinuation<Void, Error>?
    private var queuedAttentionWaiters: [ADSPPendingAttention] = []
    private var forwardResetWaiters: [CheckedContinuation<Void, Error>] = []

    private var terminalError: ADSPError?
    private var didNotifyClosed = false

    // MARK: Initialization

    init(
        localConnID: UInt16,
        transport: ADSPConnectionTransport,
        configuration: ADSPConfiguration = .standard
    ) {
        self.localConnID = localConnID
        self.localSocket = transport.localSocket
        self.localAddress = transport.localAddress
        self.configuration = configuration
        self.transport = transport
        self.stateMachine = ADSPStateMachine(localConnID: localConnID, configuration: configuration)

        let (attnStream, attnCont) = AsyncStream.makeStream(of: ADSPAttentionMessage.self)
        self.attentionMessages = attnStream
        self.attentionContinuation = attnCont

        let (resetStream, resetCont) = AsyncStream.makeStream(of: Void.self)
        self.forwardResets = resetStream
        self.forwardResetContinuation = resetCont
    }

    deinit {
        readerTask?.cancel()
        timerTask?.cancel()
        attentionContinuation.finish()
        forwardResetContinuation.finish()
    }

    // MARK: - Client Dialers

    /// Actively open an ADSP connection to `destination` by allocating a socket on `node`.
    ///
    /// The socket opened on `node` is owned by the connection and closed automatically
    /// when the connection closes or if the handshake fails.
    public static func connect(
        to destination: AppleTalkAddress,
        using node: AppleTalkNode,
        localSocket: UInt8? = nil,
        addressFilter: AppleTalkAddress? = nil,
        configuration: ADSPConfiguration = .standard
    ) async throws -> ADSPConnection {
        let socket = try await node.openSocket(localSocket)
        let connID = UInt16.random(in: 1...UInt16.max)
        let conn = ADSPConnection(
            localConnID: connID,
            transport: .ownedIO(
                io: socket,
                localSocket: socket.number,
                localAddress: socket.address,
                closeIOOnTeardown: true
            ),
            configuration: configuration
        )
        do {
            try await conn.performActiveOpen(to: destination, addressFilter: addressFilter)
            return conn
        } catch {
            await conn.close(abort: true)
            throw error
        }
    }

    /// Actively open an ADSP connection to `destination` over an already-bound `AppleTalkBoundSocketIO`
    /// (such as an `AppleTalkSocket`).
    ///
    /// The caller retains ownership of `io` (it is not closed when the connection closes unless
    /// `closeIOOnTeardown` is `true`).
    public static func connect(
        to destination: AppleTalkAddress,
        over io: any AppleTalkBoundSocketIO,
        addressFilter: AppleTalkAddress? = nil,
        configuration: ADSPConfiguration = .standard,
        closeIOOnTeardown: Bool = false
    ) async throws -> ADSPConnection {
        let connID = UInt16.random(in: 1...UInt16.max)
        let conn = ADSPConnection(
            localConnID: connID,
            transport: .ownedIO(
                io: io,
                localSocket: io.boundAddress.socket,
                localAddress: io.boundAddress,
                closeIOOnTeardown: closeIOOnTeardown
            ),
            configuration: configuration
        )
        do {
            try await conn.performActiveOpen(to: destination, addressFilter: addressFilter)
            return conn
        } catch {
            await conn.close(abort: true)
            throw error
        }
    }

    /// Actively open an ADSP connection to `destination` over an arbitrary `AppleTalkDatagramIO`.
    public static func connect(
        to destination: AppleTalkAddress,
        over io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        addressFilter: AppleTalkAddress? = nil,
        configuration: ADSPConfiguration = .standard,
        closeIOOnTeardown: Bool = false
    ) async throws -> ADSPConnection {
        let connID = UInt16.random(in: 1...UInt16.max)
        let conn = ADSPConnection(
            localConnID: connID,
            transport: .ownedIO(
                io: io,
                localSocket: localSocket,
                localAddress: nil,
                closeIOOnTeardown: closeIOOnTeardown
            ),
            configuration: configuration
        )
        do {
            try await conn.performActiveOpen(to: destination, addressFilter: addressFilter)
            return conn
        } catch {
            await conn.close(abort: true)
            throw error
        }
    }

    // MARK: - Internal Handshake Entry Points

    func performActiveOpen(
        to destination: AppleTalkAddress,
        addressFilter: AppleTalkAddress?
    ) async throws {
        startReaderIfNeeded()
        let actions = stateMachine.initiateOpen(to: destination, addressFilter: addressFilter)
        let now = ContinuousClock.now
        openDeadline = now.advanced(by: configuration.openRetryInterval)
        await executeActions(actions, now: now)
        rescheduleTimer(now: now)
        try await waitUntilOpen()
    }

    func startPassiveOpen(
        request: ADSPPacket,
        from source: AppleTalkAddress
    ) async -> Bool {
        let now = ContinuousClock.now
        let actions = stateMachine.acceptOpenRequest(request, from: source)
        if stateMachine.state == .openingPassive {
            openDeadline = now.advanced(by: configuration.openRetryInterval)
        }
        await executeActions(actions, now: now)
        rescheduleTimer(now: now)
        return stateMachine.state == .openingPassive
    }

    func waitUntilOpen() async throws {
        if stateMachine.state == .open { return }
        if stateMachine.state == .closed {
            throw terminalError ?? ADSPError.connectionClosed
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if stateMachine.state == .open {
                continuation.resume()
            } else if stateMachine.state == .closed {
                continuation.resume(throwing: terminalError ?? ADSPError.connectionClosed)
            } else {
                openWaiters.append(continuation)
            }
        }
    }

    func deliverIncoming(packet: ADSPPacket, from source: AppleTalkAddress) async {
        let now = ContinuousClock.now
        let wasOpenOrClosing = stateMachine.state == .open || stateMachine.state == .closing
        let hadUnacked = stateMachine.hasUnackedSendData || stateMachine.hasUnsentSendData
        let prevFirstRtmt = stateMachine.firstRtmtSeq

        let actions = stateMachine.receive(packet: packet, from: source)

        // Reset probe timer on any valid packet received for this connection (Ch. 12 p. 12-5).
        if (stateMachine.state == .open || stateMachine.state == .closing),
           source == stateMachine.remoteAddress,
           packet.header.sourceConnID == stateMachine.remoteConnID {
            probeDeadline = now.advanced(by: configuration.probeInterval)
        }

        // Update retransmit timer when ACK advances or queue empties.
        if stateMachine.needsRetransmitTimer {
            if !hadUnacked || stateMachine.firstRtmtSeq != prevFirstRtmt || retransmitDeadline == nil {
                retransmitDeadline = now.advanced(by: configuration.retransmitInterval)
            }
        } else {
            retransmitDeadline = nil
        }

        if !stateMachine.needsOpenTimer {
            openDeadline = nil
        }
        if !stateMachine.needsAttentionTimer {
            attentionDeadline = nil
        }
        if !stateMachine.needsForwardResetTimer {
            forwardResetDeadline = nil
        }
        if !wasOpenOrClosing && stateMachine.state == .open {
            probeDeadline = now.advanced(by: configuration.probeInterval)
        }

        await executeActions(actions, now: now)
        rescheduleTimer(now: now)
    }

    // MARK: - Public Data Stream API

    /// Send bytes on the reliable ordered ADSP stream, optionally marking End-of-Message (`eom`).
    ///
    /// Automatically segments payloads exceeding 572 bytes and applies backpressure
    /// if the local send buffer is full.
    public func send(_ data: Data, eom: Bool = false) async throws {
        guard !data.isEmpty || eom else { return }

        // Apply backpressure when local send buffer is saturated, chunking very large writes
        // if needed so a single write larger than `maxSendBufferSize` still succeeds smoothly.
        let maxChunk = max(ADSPConstants.maxDataPayloadSize, configuration.maxSendBufferSize)
        if data.count > maxChunk {
            var offset = data.startIndex
            while offset < data.endIndex {
                let end = min(data.endIndex, offset + maxChunk)
                let isLast = end == data.endIndex
                try await sendSingleChunk(Data(data[offset..<end]), eom: isLast ? eom : false)
                offset = end
            }
            return
        }

        try await sendSingleChunk(data, eom: eom)
    }

    private func sendSingleChunk(_ data: Data, eom: Bool) async throws {
        while true {
            guard stateMachine.state == .open else {
                throw terminalError ?? ADSPError.connectionClosed
            }
            let needed = data.count + (eom ? 1 : 0)
            if stateMachine.queuedSendCount == 0 || stateMachine.queuedSendCount + needed <= configuration.maxSendBufferSize {
                break
            }
            try await waitForSendSpace()
        }

        guard stateMachine.state == .open else {
            throw terminalError ?? ADSPError.connectionClosed
        }

        let now = ContinuousClock.now
        let actions = stateMachine.enqueueSend(data, eom: eom)
        if stateMachine.needsRetransmitTimer && retransmitDeadline == nil {
            retransmitDeadline = now.advanced(by: configuration.retransmitInterval)
        }
        await executeActions(actions, now: now)
        rescheduleTimer(now: now)
    }

    /// Wait until all currently enqueued outbound data has been acknowledged by the remote peer.
    public func flush() async throws {
        guard stateMachine.state == .open || stateMachine.state == .closing else {
            if stateMachine.isSendQueueEmpty && terminalError == nil {
                return
            }
            throw terminalError ?? ADSPError.connectionClosed
        }
        if stateMachine.isSendQueueEmpty { return }
        let targetSeq = stateMachine.nextEnqueueSeq
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if ADSPSequence.greaterThanOrEqual(stateMachine.firstRtmtSeq, targetSeq) {
                    continuation.resume()
                } else if stateMachine.state == .closed {
                    continuation.resume(throwing: terminalError ?? ADSPError.connectionClosed)
                } else {
                    flushWaiters.append(ADSPFlushWaiter(id: waiterID, targetSeq: targetSeq, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelFlushWaiter(id: waiterID) }
        }
    }

    /// Receive up to `maxBytes` of contiguous in-order data (stopping at an EOM boundary).
    ///
    /// - Returns: `ADSPReceivedData` (with `eom == true` at message boundaries, including
    ///   zero-byte EOM-only packets), or `nil` on clean EOF once all buffered data has been read.
    /// - Throws: `ADSPError` if the connection failed abnormally (e.g., probe timeout).
    public func receive(maxBytes: Int = 65535) async throws -> ADSPReceivedData? {
        let clampedMax = max(1, maxBytes)

        if stateMachine.hasReadableData {
            let now = ContinuousClock.now
            let (chunk, actions) = stateMachine.consumeReceived(maxBytes: clampedMax)
            await executeActions(actions, now: now)
            return chunk
        }

        if stateMachine.state == .closed {
            if let error = terminalError {
                throw error
            }
            return nil
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if stateMachine.hasReadableData {
                    let (chunk, actions) = stateMachine.consumeReceived(maxBytes: clampedMax)
                    if !actions.isEmpty {
                        Task { await self.executeActions(actions, now: .now) }
                    }
                    continuation.resume(returning: chunk)
                } else if stateMachine.state == .closed {
                    if let error = terminalError {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: nil)
                    }
                } else {
                    receiveWaiters.append(ADSPReceiveWaiter(id: waiterID, maxBytes: clampedMax, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelReceiveWaiter(id: waiterID) }
        }
    }

    /// Async stream view over ``receive(maxBytes:)`` for `for try await` consumption.
    public nonisolated var incomingData: AsyncThrowingStream<ADSPReceivedData, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    while let chunk = try await self.receive() {
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Public Attention API

    /// Send an out-of-band Attention message (`code` in `0x0000...0xEFFF`, `data.count <= 570`)
    /// and wait until the remote peer acknowledges it.
    ///
    /// Concurrent callers are serialized automatically to uphold ADSP's stop-and-wait
    /// attention sequencing rule (Ch. 12 p. 12-20).
    public func sendAttention(code: UInt16, data: Data = Data()) async throws {
        guard code <= ADSPConstants.maxAttentionCode else {
            throw ADSPError.invalidAttentionCode(code)
        }
        guard data.count <= ADSPConstants.maxAttentionDataSize else {
            throw ADSPError.attentionDataTooLarge(data.count)
        }
        guard stateMachine.state == .open else {
            throw terminalError ?? ADSPError.connectionClosed
        }

        let message = ADSPAttentionMessage(code: code, data: data)
        let waiterID = UUID()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if stateMachine.state != .open {
                    continuation.resume(throwing: terminalError ?? ADSPError.connectionClosed)
                    return
                }
                if stateMachine.inFlightAttention == nil {
                    do {
                        let now = ContinuousClock.now
                        let actions = try stateMachine.sendAttention(message)
                        inFlightAttentionWaiter = continuation
                        attentionDeadline = now.advanced(by: configuration.attentionRetransmitInterval)
                        rescheduleTimer(now: now)
                        Task { await self.executeActions(actions, now: now) }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } else {
                    queuedAttentionWaiters.append(ADSPPendingAttention(id: waiterID, message: message, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelQueuedAttention(id: waiterID) }
        }
    }

    // MARK: - Public Forward Reset API

    /// Issue a Forward Reset (`0x86`), discarding unsent/unacked outbound data and
    /// instructing the remote peer to discard undelivered receive data, then wait for
    /// Forward Reset Acknowledgment (`0x87`).
    public func forwardReset() async throws {
        guard stateMachine.state == .open else {
            throw terminalError ?? ADSPError.connectionClosed
        }

        let now = ContinuousClock.now
        let actions = stateMachine.initiateForwardReset()
        forwardResetDeadline = now.advanced(by: configuration.forwardResetRetransmitInterval)
        retransmitDeadline = nil
        await executeActions(actions, now: now)
        rescheduleTimer(now: now)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if stateMachine.pendingForwardResetSeq == nil {
                if stateMachine.state == .closed {
                    continuation.resume(throwing: terminalError ?? ADSPError.connectionClosed)
                } else {
                    continuation.resume()
                }
            } else {
                forwardResetWaiters.append(continuation)
            }
        }
    }

    // MARK: - Public Close API

    /// Close the connection.
    ///
    /// - Parameter abort: When `false` (default), drains unacknowledged send data up to
    ///   `configuration.closeDrainTimeout` before sending `Close Connection Advice (0x85)`.
    ///   When `true`, sends `Close Advice` immediately and tears down.
    public func close(abort: Bool = false) async {
        let now = ContinuousClock.now
        let actions = stateMachine.initiateClose(abort: abort)
        if stateMachine.state == .closing {
            closeDrainDeadline = now.advanced(by: configuration.closeDrainTimeout)
            if stateMachine.needsRetransmitTimer && retransmitDeadline == nil {
                retransmitDeadline = now.advanced(by: configuration.retransmitInterval)
            }
        }
        await executeActions(actions, now: now)
        rescheduleTimer(now: now)

        // If draining cleanly, wait until the state machine finishes draining or times out.
        if stateMachine.state == .closing {
            let drainEnd = closeDrainDeadline ?? now.advanced(by: configuration.closeDrainTimeout)
            while stateMachine.state == .closing {
                let remaining = drainEnd - ContinuousClock.now
                if remaining <= .zero {
                    let forceActions = stateMachine.forceClose(error: nil)
                    await executeActions(forceActions, now: .now)
                    break
                }
                let step = min(remaining, .milliseconds(25))
                try? await Task.sleep(for: step)
            }
        }
    }

    // MARK: - Reader & Timer Loops

    private func startReaderIfNeeded() {
        guard readerTask == nil else { return }
        guard case .ownedIO(let io, _, _, _) = transport else { return }

        readerTask = Task { [weak self] in
            while !Task.isCancelled {
                let datagram: AppleTalkDatagram?
                do {
                    datagram = try await io.readDDP()
                } catch {
                    if let self {
                        await self.handleTransportFailure()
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
                await self.deliverIncoming(packet: packet, from: source)
                if await self.state == .closed {
                    return
                }
            }
        }
    }

    private func handleTransportFailure() async {
        guard stateMachine.state != .closed else { return }
        let actions = stateMachine.forceClose(error: .connectionClosed)
        await executeActions(actions, now: .now)
    }

    private func rescheduleTimer(now: ContinuousClock.Instant) {
        if stateMachine.state == .closed {
            timerTask?.cancel()
            timerTask = nil
            scheduledWakeup = nil
            return
        }

        let candidates = [
            openDeadline,
            retransmitDeadline,
            probeDeadline,
            attentionDeadline,
            forwardResetDeadline,
            closeDrainDeadline,
        ].compactMap { $0 }

        guard let earliest = candidates.min() else {
            timerTask?.cancel()
            timerTask = nil
            scheduledWakeup = nil
            return
        }

        if let current = scheduledWakeup, current <= earliest, timerTask != nil {
            return
        }

        timerTask?.cancel()
        scheduledWakeup = earliest
        timerTask = Task { [weak self] in
            if earliest > ContinuousClock.now {
                try? await Task.sleep(until: earliest, clock: .continuous)
            }
            guard !Task.isCancelled, let self else { return }
            await self.handleTimerWakeup()
        }
    }

    private func handleTimerWakeup() async {
        scheduledWakeup = nil
        timerTask = nil
        let now = ContinuousClock.now

        if let deadline = openDeadline, now >= deadline {
            let actions = stateMachine.onOpenTimerExpired()
            openDeadline = stateMachine.needsOpenTimer ? now.advanced(by: configuration.openRetryInterval) : nil
            await executeActions(actions, now: now)
        }

        if let deadline = retransmitDeadline, now >= deadline {
            let actions = stateMachine.onRetransmitTimerExpired()
            retransmitDeadline = stateMachine.needsRetransmitTimer ? now.advanced(by: configuration.retransmitInterval) : nil
            await executeActions(actions, now: now)
        }

        if let deadline = attentionDeadline, now >= deadline {
            let actions = stateMachine.onAttentionTimerExpired()
            attentionDeadline = stateMachine.needsAttentionTimer ? now.advanced(by: configuration.attentionRetransmitInterval) : nil
            await executeActions(actions, now: now)
        }

        if let deadline = forwardResetDeadline, now >= deadline {
            let actions = stateMachine.onForwardResetTimerExpired()
            forwardResetDeadline = stateMachine.needsForwardResetTimer ? now.advanced(by: configuration.forwardResetRetransmitInterval) : nil
            await executeActions(actions, now: now)
        }

        if let deadline = probeDeadline, now >= deadline {
            let actions = stateMachine.onProbeTimerExpired()
            probeDeadline = stateMachine.needsProbeTimer ? now.advanced(by: configuration.probeInterval) : nil
            await executeActions(actions, now: now)
        }

        if let deadline = closeDrainDeadline, now >= deadline {
            closeDrainDeadline = nil
            if stateMachine.state == .closing {
                let actions = stateMachine.forceClose(error: nil)
                await executeActions(actions, now: now)
            }
        }

        rescheduleTimer(now: now)
    }

    // MARK: - Action Execution

    private func executeActions(_ actions: [ADSPAction], now: ContinuousClock.Instant) async {
        for action in actions {
            switch action {
            case .send(let packet, let destination):
                await transmitPacket(packet, to: destination)

            case .opened:
                openDeadline = nil
                probeDeadline = now.advanced(by: configuration.probeInterval)
                let waiters = openWaiters
                openWaiters.removeAll()
                for w in waiters { w.resume() }

            case .dataAvailable:
                await drainReceiveWaiters(now: now)

            case .sendSpaceAvailable:
                resumeSendSpaceAndFlushWaiters()

            case .attentionReceived(let message):
                attentionContinuation.yield(message)

            case .attentionAcknowledged:
                attentionDeadline = nil
                let waiter = inFlightAttentionWaiter
                inFlightAttentionWaiter = nil
                waiter?.resume()
                await startNextQueuedAttention(now: now)

            case .forwardResetReceived:
                forwardResetContinuation.yield(())

            case .forwardResetAcknowledged:
                forwardResetDeadline = nil
                let waiters = forwardResetWaiters
                forwardResetWaiters.removeAll()
                for w in waiters { w.resume() }

            case .closed(let error):
                await handleClosed(error: error)
            }
        }
    }

    private func transmitPacket(_ packet: ADSPPacket, to destination: AppleTalkAddress) async {
        let encoded: Data
        do {
            encoded = try ADSPWire.encode(packet)
        } catch {
            adspLogger.error("ADSP encode failed: \(error)")
            return
        }

        do {
            switch transport {
            case .ownedIO(let io, let sock, _, _):
                try await io.sendDDP(
                    destination: destination,
                    sourceSocket: sock,
                    protocolType: ADSPConstants.ddpType,
                    payload: encoded
                )
            case .multiplexed(_, _, let sendPacket, _):
                try await sendPacket(destination, encoded)
            }
        } catch {
            adspLogger.debug("ADSP sendDDP to \(destination) failed: \(error)")
        }
    }

    private func drainReceiveWaiters(now: ContinuousClock.Instant) async {
        while !receiveWaiters.isEmpty && stateMachine.hasReadableData {
            let waiter = receiveWaiters.removeFirst()
            let (chunk, actions) = stateMachine.consumeReceived(maxBytes: waiter.maxBytes)
            waiter.continuation.resume(returning: chunk)
            if !actions.isEmpty {
                await executeActions(actions, now: now)
            }
        }
    }

    private func resumeSendSpaceAndFlushWaiters() {
        if !sendSpaceWaiters.isEmpty && stateMachine.queuedSendCount < configuration.maxSendBufferSize {
            let waiters = sendSpaceWaiters
            sendSpaceWaiters.removeAll()
            for w in waiters { w.continuation.resume() }
        }

        if !flushWaiters.isEmpty {
            var remaining: [ADSPFlushWaiter] = []
            for w in flushWaiters {
                if ADSPSequence.greaterThanOrEqual(stateMachine.firstRtmtSeq, w.targetSeq) {
                    w.continuation.resume()
                } else {
                    remaining.append(w)
                }
            }
            flushWaiters = remaining
        }
    }

    private func startNextQueuedAttention(now: ContinuousClock.Instant) async {
        guard stateMachine.state == .open,
              stateMachine.inFlightAttention == nil,
              !queuedAttentionWaiters.isEmpty else {
            return
        }
        let next = queuedAttentionWaiters.removeFirst()
        do {
            let actions = try stateMachine.sendAttention(next.message)
            inFlightAttentionWaiter = next.continuation
            attentionDeadline = now.advanced(by: configuration.attentionRetransmitInterval)
            await executeActions(actions, now: now)
        } catch {
            next.continuation.resume(throwing: error)
        }
    }

    private func handleClosed(error: ADSPError?) async {
        if terminalError == nil {
            terminalError = error
        }

        openDeadline = nil
        retransmitDeadline = nil
        probeDeadline = nil
        attentionDeadline = nil
        forwardResetDeadline = nil
        closeDrainDeadline = nil
        timerTask?.cancel()
        timerTask = nil
        scheduledWakeup = nil

        let closeErr = terminalError ?? ADSPError.connectionClosed

        let oWaiters = openWaiters
        openWaiters.removeAll()
        for w in oWaiters { w.resume(throwing: closeErr) }

        let sWaiters = sendSpaceWaiters
        sendSpaceWaiters.removeAll()
        for w in sWaiters { w.continuation.resume(throwing: closeErr) }

        let fWaiters = flushWaiters
        flushWaiters.removeAll()
        for w in fWaiters { w.continuation.resume(throwing: closeErr) }

        if let attnWaiter = inFlightAttentionWaiter {
            inFlightAttentionWaiter = nil
            attnWaiter.resume(throwing: closeErr)
        }
        let qAttn = queuedAttentionWaiters
        queuedAttentionWaiters.removeAll()
        for w in qAttn { w.continuation.resume(throwing: closeErr) }

        let rResetWaiters = forwardResetWaiters
        forwardResetWaiters.removeAll()
        for w in rResetWaiters { w.resume(throwing: closeErr) }

        // Deliver any already-buffered data to waiting readers before signaling EOF/error.
        await drainReceiveWaiters(now: .now)
        let rWaiters = receiveWaiters
        receiveWaiters.removeAll()
        for w in rWaiters {
            if let err = terminalError {
                w.continuation.resume(throwing: err)
            } else {
                w.continuation.resume(returning: nil)
            }
        }

        attentionContinuation.finish()
        forwardResetContinuation.finish()

        if !didNotifyClosed {
            didNotifyClosed = true
            switch transport {
            case .ownedIO(let io, _, _, let closeIO):
                readerTask?.cancel()
                readerTask = nil
                if closeIO {
                    await io.close()
                }
            case .multiplexed(_, _, _, let onClosed):
                await onClosed()
            }
        }
    }

    // MARK: - Waiter Cancellation Helpers

    private func waitForSendSpace() async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if stateMachine.state != .open {
                    continuation.resume(throwing: terminalError ?? ADSPError.connectionClosed)
                } else if stateMachine.queuedSendCount < configuration.maxSendBufferSize {
                    continuation.resume()
                } else {
                    sendSpaceWaiters.append(ADSPSendSpaceWaiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelSendSpaceWaiter(id: waiterID) }
        }
    }

    private func cancelReceiveWaiter(id: UUID) {
        if let idx = receiveWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = receiveWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func cancelSendSpaceWaiter(id: UUID) {
        if let idx = sendSpaceWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = sendSpaceWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func cancelFlushWaiter(id: UUID) {
        if let idx = flushWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = flushWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func cancelQueuedAttention(id: UUID) {
        if let idx = queuedAttentionWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = queuedAttentionWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }
}
