// ADSPConnection.swift
// AppleTalkCore
//
// Async/await full-duplex reliable ADSP connection actor built over
// `ADSPStateMachine` and `AppleTalkNode` / `AppleTalkDatagramIO`, implementing
// *Inside AppleTalk, Second Edition* (1990), Chapter 12 ("AppleTalk Data
// Stream Protocol", pp. 12-1–12-39).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Logging

private let adspLogger = Logger(label: "com.codebutler.aftertalk.adsp")

/// Underlying datagram transport driving an ``ADSPConnection``.
///
/// An active client connection typically owns its own `AppleTalkSocket` / `AppleTalkDatagramIO`
/// read loop (`.ownedIO`), while server connections accepted by ``ADSPListener`` share a
/// single listening socket and receive demultiplexed packets via `.multiplexed`
/// ("Connection states", p. 12-5; "Connection identifiers", p. 12-6).
enum ADSPConnectionTransport: Sendable {
    /// Dedicated datagram I/O read directly by this connection's background reader task.
    case ownedIO(
        io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        localAddress: AppleTalkAddress?,
        closeIOOnTeardown: Bool
    )
    /// Multiplexed socket owned by ``ADSPListener``; incoming packets are pushed via
    /// ``ADSPConnection/deliverIncoming(packet:from:)``.
    case multiplexed(
        localSocket: UInt8,
        localAddress: AppleTalkAddress?,
        sendPacket: @Sendable (AppleTalkAddress, Data) async throws -> Void,
        onClosed: @Sendable () async -> Void
    )

    /// Bound AppleTalk socket number for this transport.
    var localSocket: UInt8 {
        switch self {
        case .ownedIO(_, let sock, _, _), .multiplexed(let sock, _, _, _):
            return sock
        }
    }

    /// Full local AppleTalk internet socket address, if known.
    var localAddress: AppleTalkAddress? {
        switch self {
        case .ownedIO(_, _, let addr, _), .multiplexed(_, let addr, _, _):
            return addr
        }
    }
}

/// Allocates non-zero 16-bit ADSP connection identifiers (`1...0xFFFF`) per *Inside AppleTalk,
/// Second Edition*, Ch. 12 ("Connection identifiers", p. 12-6).
///
/// Initializes `LastConnID` randomly and increments modulo `0xFFFF`, wrapping `0xFFFF -> 1`
/// and skipping `0` (reserved as "unknown") as well as any ConnID currently open on the socket.
struct ADSPConnIDAllocator: Sendable {
    private var nextID: UInt16

    /// Seed the allocator with a random non-zero starting ID (p. 12-6).
    init(seed: UInt16 = UInt16.random(in: 1...UInt16.max)) {
        self.nextID = seed == 0 ? 1 : seed
    }

    /// Return the next unused non-zero connection ID, or `nil` if all 65,535 IDs are active.
    mutating func allocate(avoiding inUse: Set<UInt16> = []) -> UInt16? {
        var candidate = nextID
        for _ in 0..<Int(UInt16.max) {
            if candidate == 0 { candidate = 1 }
            // Wrap ConnIDMax ($FFFF) back to 1, never returning 0 ("Connection identifiers", p. 12-6).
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

/// Pending async reader waiting for in-order data or EOF.
private struct ADSPReceiveWaiter {
    let id: UUID
    let maxBytes: Int
    let continuation: CheckedContinuation<ADSPReceivedData?, any Error>
}

/// Pending async writer waiting for `requiredUnits` of local send-buffer capacity.
private struct ADSPSendSpaceWaiter {
    let id: UUID
    let requiredUnits: Int
    let continuation: CheckedContinuation<Void, any Error>
}

/// Pending ``ADSPConnection/flush()`` waiter tracking acknowledgment of `targetSeq`.
private struct ADSPFlushWaiter {
    let id: UUID
    let targetSeq: UInt32
    let continuation: CheckedContinuation<Void, any Error>
}

/// Active in-flight ``ADSPConnection/sendAttention(code:data:)`` waiter tracked by ID so
/// task cancellation resumes the caller immediately while keeping wire retransmission intact.
private struct ADSPInFlightAttentionWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, any Error>
}

/// Pending async reader waiting for a buffered inbound Attention message.
private struct ADSPAttentionReceiveWaiter {
    let id: UUID
    let continuation: CheckedContinuation<ADSPAttentionMessage?, Never>
}

/// Queued Attention message awaiting its turn under ADSP's stop-and-wait rule
/// ("Attention messages", p. 12-21).
private struct ADSPPendingAttention {
    let id: UUID
    let message: ADSPAttentionMessage
    let continuation: CheckedContinuation<Void, any Error>
}

/// A full-duplex, reliable, ordered, flow-controlled ADSP connection (DDP type 7) per
/// *Inside AppleTalk, Second Edition*, Chapter 12 ("ADSP services", p. 12-4; "Connections",
/// pp. 12-4–12-6; "Data flow", pp. 12-6–12-11; "Attention messages", pp. 12-19–12-22;
/// "Connection opening", pp. 12-22–12-38; "Connection closing", pp. 12-38–12-39).
///
/// Wraps ``ADSPStateMachine`` in a Swift `actor` with deadline-driven `ContinuousClock`
/// timers (open retry, data retransmit/zero-window probe, 30 s keepalive probe, Attention
/// retransmit, Forward Reset retransmit, and graceful-close drain) and clean `async`/`await`
/// APIs:
/// - Client dialing via ``connect(to:using:localSocket:addressFilter:configuration:)``
///   and ``connect(to:over:localSocket:addressFilter:configuration:closeIOOnTeardown:)``
/// - Server-side connections yielded by ``ADSPListener``
/// - Segmented reliable byte stream with EOM boundaries (``send(_:eom:)``, ``flush()``,
///   ``receive(maxBytes:)``, ``incomingData``)
/// - Out-of-band stop-and-wait Attention messages (``sendAttention(code:data:)``,
///   ``attentionMessages``)
/// - Forward Reset (``forwardReset()``, ``forwardResets``)
/// - Graceful or immediate close (``close(abort:)``)
public actor ADSPConnection {
    // MARK: Public Identity & Streams

    /// Local non-zero ADSP connection identifier (`LocConnID`, `1...65535`; p. 12-6).
    public nonisolated let localConnID: UInt16

    /// Local AppleTalk socket number carrying this connection's DDP type 7 packets.
    public nonisolated let localSocket: UInt8

    /// Local AppleTalk internet socket address, when backed by a bound socket.
    public nonisolated let localAddress: AppleTalkAddress?

    /// Timing and buffer configuration applied to this connection.
    public nonisolated let configuration: ADSPConfiguration

    /// Demand-driven stream of accepted out-of-band Attention messages from the remote peer
    /// ("Attention messages", pp. 12-19–12-22). Pulls via ``receiveAttention()`` only when
    /// awaited, preserving bounded receive-buffer backpressure (`configuration.maxBufferedAttentions`).
    /// Finishes once the connection closes and all buffered attention messages are consumed.
    public nonisolated var attentionMessages: AsyncStream<ADSPAttentionMessage> {
        AsyncStream {
            await self.receiveAttention()
        }
    }

    /// Stream yielding each time the remote peer issues a valid Forward Reset (`0x86`)
    /// that discards unread local receive data ("Forward resets", pp. 12-9–12-10).
    public nonisolated let forwardResets: AsyncStream<Void>

    /// Current connection lifecycle state ("Connection states", p. 12-5).
    public var state: ADSPConnectionState { stateMachine.state }

    /// Remote peer's AppleTalk internet socket address (`RemAddr`, p. 12-22).
    public var remoteAddress: AppleTalkAddress? { stateMachine.remoteAddress }

    /// Remote peer's ADSP connection identifier (`RemConnID`, p. 12-22; `0` until established).
    public var remoteConnID: UInt16 { stateMachine.remoteConnID }

    // MARK: Internal State

    private var stateMachine: ADSPStateMachine
    private let transport: ADSPConnectionTransport
    private let forwardResetContinuation: AsyncStream<Void>.Continuation

    private var readerTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?

    private var openDeadline: ContinuousClock.Instant?
    private var retransmitDeadline: ContinuousClock.Instant?
    private var probeDeadline: ContinuousClock.Instant?
    private var attentionDeadline: ContinuousClock.Instant?
    private var forwardResetDeadline: ContinuousClock.Instant?
    private var closeDrainDeadline: ContinuousClock.Instant?
    private var closeDrainLimit: ContinuousClock.Instant?
    private var scheduledWakeup: ContinuousClock.Instant?
    /// Active unambiguous RTT timing sample (Karn's algorithm: cleared on retransmit so only
    /// first-transmission ACKs feed ``ADSPStateMachine/recordRTTSample(_:)``; `.DSP` `FUN_000019a4`,
    /// `OTLib$adsp` `CD30:30` `FUN_10002b8c`).
    private var rttMeasurement: (targetSeq: UInt32, sentAt: ContinuousClock.Instant)?

    private var openWaiters: [CheckedContinuation<Void, any Error>] = []
    private var receiveWaiters: [ADSPReceiveWaiter] = []
    private var attentionReceiveWaiters: [ADSPAttentionReceiveWaiter] = []
    private var sendSpaceWaiters: [ADSPSendSpaceWaiter] = []
    private var flushWaiters: [ADSPFlushWaiter] = []
    private var inFlightAttentionWaiter: ADSPInFlightAttentionWaiter?
    private var queuedAttentionWaiters: [ADSPPendingAttention] = []
    private var forwardResetWaiters: [CheckedContinuation<Void, any Error>] = []

    private var terminalError: ADSPError?
    private var didNotifyClosed = false

    // MARK: Initialization

    /// Create an unstarted ADSP connection bound to `transport`.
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

        let (resetStream, resetCont) = AsyncStream.makeStream(
            of: Void.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        self.forwardResets = resetStream
        self.forwardResetContinuation = resetCont
    }

    deinit {
        readerTask?.cancel()
        timerTask?.cancel()
        forwardResetContinuation.finish()
    }

    // MARK: - Client Dialers

    /// Actively open an ADSP connection to `destination` by allocating a socket on `node`
    /// and running the 3-way open handshake ("Connection-opening dialog", pp. 12-24–12-25,
    /// Fig. 12-8 p. 12-25).
    ///
    /// The socket opened on `node` is owned by the connection and closed automatically
    /// when the connection closes or if the open handshake fails.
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

    /// Actively open an ADSP connection to `destination` over an already-bound
    /// ``AppleTalkBoundSocketIO`` (such as an ``AppleTalkSocket``).
    ///
    /// Supports both standard 3-way open (Fig. 12-8, p. 12-25) and simultaneous open
    /// when both peers dial each other's known sockets (Fig. 12-9, p. 12-26).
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

    /// Actively open an ADSP connection to `destination` over an arbitrary ``AppleTalkDatagramIO``.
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

    /// Launch the reader loop (if `.ownedIO`), send `OpenReq (0x81)`, arm the open retry
    /// timer, and suspend until the connection reaches `.open` or fails.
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

    /// Accept an incoming `OpenReq (0x81)` on a passive listener-hosted connection,
    /// sending `OpenReqAck (0x83)` and arming the open retry timer (Fig. 12-8, p. 12-25).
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

    /// Suspend until the connection completes its open handshake or terminates with an error.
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

    /// Feed a decoded incoming ADSP packet into ``ADSPStateMachine``, update timers
    /// (including resetting the 30 s probe timer per p. 12-5), and execute emitted actions.
    func deliverIncoming(packet: ADSPPacket, from source: AppleTalkAddress) async {
        let now = ContinuousClock.now
        let wasOpenOrClosing = stateMachine.state == .open || stateMachine.state == .closing
        let hadUnacked = stateMachine.hasUnackedSendData || stateMachine.hasUnsentSendData
        let prevFirstRtmt = stateMachine.firstRtmtSeq

        let actions = stateMachine.receive(packet: packet, from: source)

        // Feed unambiguous RTT sample to Jacobson SRTT/RTTVAR estimator when our timed
        // segment is acknowledged (Karn's algorithm; .DSP FUN_000019a4, OTLib$adsp FUN_10002b8c).
        if stateMachine.firstRtmtSeq != prevFirstRtmt,
           let sample = rttMeasurement,
           ADSPSequence.greaterThanOrEqual(stateMachine.firstRtmtSeq, sample.targetSeq) {
            stateMachine.recordRTTSample(now - sample.sentAt)
            rttMeasurement = nil
        }

        // Start a fresh RTT measurement if this ACK flushed new data packets.
        // Repeated data is not measured (Karn's algorithm).
        if rttMeasurement == nil, stateMachine.hasUnackedSendData, !stateMachine.isRecoveringFromLoss,
           actions.contains(where: { if case .send(let p, _) = $0, case .data = p.body { return true }; return false }) {
            rttMeasurement = (targetSeq: stateMachine.sendSeq, sentAt: now)
        }

        // Any valid packet received from the remote end resets the connection probe timer
        // ("Half-open connections and the connection timer", p. 12-5).
        if (stateMachine.state == .open || stateMachine.state == .closing),
           source == stateMachine.remoteAddress,
           packet.header.sourceConnID == stateMachine.remoteConnID {
            probeDeadline = now.advanced(by: configuration.probeInterval)
            packetsFromPeer &+= 1
        }

        // A modem needs its time. The wait ends when nothing arrives at the peer anymore.
        if stateMachine.state == .closing, stateMachine.firstRtmtSeq != prevFirstRtmt, let latest = closeDrainLimit {
            closeDrainDeadline = min(latest, now.advanced(by: configuration.closeDrainTimeout))
        }

        // Restart the adaptive retransmit timer whenever unacked/unsent data begins or ACK progresses.
        if stateMachine.needsRetransmitTimer {
            if !hadUnacked || stateMachine.firstRtmtSeq != prevFirstRtmt || retransmitDeadline == nil {
                retransmitDeadline = now.advanced(by: stateMachine.currentRetransmitInterval)
            }
        } else {
            retransmitDeadline = nil
            rttMeasurement = nil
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

    /// Packets this connection got from its peer.
    private var packetsFromPeer: UInt64 = 0

    /// Probe the peer and tell whether anything came from it before the last probe was `interval`
    /// old ("Half-open connections and the connection timer", p. 12-5).
    func isPeerAlive(probes: Int = 3, interval: Duration = .seconds(1)) async -> Bool {
        let heardBefore = packetsFromPeer
        for _ in 0..<probes {
            await executeActions(stateMachine.probe(), now: .now)
            try? await Task.sleep(for: interval)
            if stateMachine.state == .closed || Task.isCancelled { return false }
            if packetsFromPeer != heardBefore { return true }
        }
        return false
    }

    // MARK: - Public Data Stream API

    /// Send bytes on the reliable ordered ADSP stream, optionally marking End-of-Message (`eom`).
    ///
    /// Automatically segments payloads into `<= 572`-byte ADSP Data packets ("Packet format",
    /// p. 12-12), honors the peer's sliding receive window ("Flow control and windows",
    /// pp. 12-8–12-9), and suspends for backpressure if the local send buffer is saturated.
    /// A zero-byte write with `eom == true` emits a valid zero-byte EOM-only packet (p. 12-9).
    public func send(_ data: Data, eom: Bool = false) async throws {
        guard !data.isEmpty || eom else { return }

        // Split writes larger than `maxSendBufferSize` so callers can stream arbitrarily large
        // payloads without deadlocking on local backpressure.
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

    private func canEnqueueSendUnits(_ needed: Int) -> Bool {
        stateMachine.queuedSendCount == 0
            || stateMachine.queuedSendCount + needed <= configuration.maxSendBufferSize
    }

    private func sendSingleChunk(_ data: Data, eom: Bool) async throws {
        let needed = data.count + (eom ? 1 : 0)
        while true {
            guard stateMachine.state == .open else {
                throw terminalError ?? ADSPError.connectionClosed
            }
            if canEnqueueSendUnits(needed) {
                break
            }
            try await waitForSendSpace(requiredUnits: needed)
        }

        guard stateMachine.state == .open else {
            throw terminalError ?? ADSPError.connectionClosed
        }

        let now = ContinuousClock.now
        let actions = stateMachine.enqueueSend(data, eom: eom)
        if rttMeasurement == nil && stateMachine.hasUnackedSendData {
            rttMeasurement = (targetSeq: stateMachine.sendSeq, sentAt: now)
        }
        if stateMachine.needsRetransmitTimer && retransmitDeadline == nil {
            retransmitDeadline = now.advanced(by: stateMachine.currentRetransmitInterval)
        }
        await executeActions(actions, now: now)
        rescheduleTimer(now: now)
    }

    /// Suspend until all currently enqueued outbound data and EOM markers have been
    /// acknowledged by the remote peer (`FirstRtmtSeq >= targetSeq`).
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

    /// Runs `body`, and closes the connection if that takes longer than `duration`. For a server that waits for the
    /// first message: a caller that opens connections and says nothing must not keep them.
    public nonisolated func closing<T: Sendable>(
        after duration: Duration, unless body: @Sendable () async throws -> T
    ) async rethrows -> T {
        let timer = Task {
            guard (try? await Task.sleep(for: duration)) != nil else { return }
            await self.close(abort: true)
        }
        defer { timer.cancel() }
        return try await body()
    }

    /// Receive up to `maxBytes` of contiguous in-order data, stopping at an EOM message
    /// boundary ("ADSP messages", p. 12-9).
    ///
    /// - Returns: An ``ADSPReceivedData`` chunk (with `eom == true` at message boundaries,
    ///   including zero-byte EOM-only packets), or `nil` on clean EOF once all buffered
    ///   data has been read.
    /// - Throws: ``ADSPError`` if the connection terminated abnormally (e.g. probe timeout).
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

    /// Demand-driven `AsyncThrowingStream` over ``receive(maxBytes:)`` for `for try await`
    /// consumption. Invokes ``receive(maxBytes:)`` only when the consumer awaits the next
    /// element, allowing a slow reader to naturally close the ADSP receive window (`PktRecvWdw`)
    /// rather than buffering unbounded memory ("Flow control and windows", pp. 12-8–12-9).
    public nonisolated var incomingData: AsyncThrowingStream<ADSPReceivedData, any Error> {
        AsyncThrowingStream {
            try await self.receive()
        }
    }

    // MARK: - Public Attention API

    /// Receive the next buffered out-of-band Attention message, or `nil` once the connection
    /// has closed and all buffered attention messages have been drained.
    ///
    /// Consuming a message frees a slot in the bounded attention receive buffer
    /// (`configuration.maxBufferedAttentions`; "Attention messages", p. 12-21).
    public func receiveAttention() async -> ADSPAttentionMessage? {
        if let msg = stateMachine.consumeReceivedAttention() {
            return msg
        }
        if stateMachine.state == .closed {
            return nil
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ADSPAttentionMessage?, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else if let msg = stateMachine.consumeReceivedAttention() {
                    continuation.resume(returning: msg)
                } else if stateMachine.state == .closed {
                    continuation.resume(returning: nil)
                } else {
                    attentionReceiveWaiters.append(ADSPAttentionReceiveWaiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelAttentionReceiveWaiter(id: waiterID) }
        }
    }

    /// Send an out-of-band Attention message (`code` in `0x0000...0xEFFF`, `data.count <= 570`)
    /// and suspend until the remote peer acknowledges it via `AttentionAck (0x90)` or a
    /// reverse `Attention (0x50)` packet ("Attention messages", pp. 12-19–12-22).
    ///
    /// Concurrent callers are serialized automatically to enforce ADSP's stop-and-wait
    /// requirement of at most one unacknowledged Attention message per direction (p. 12-21).
    /// Cancelling the calling task resumes immediately with `CancellationError` while keeping
    /// wire retransmission of any already-sent Attention packet intact until acknowledged or closed.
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
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if stateMachine.state != .open {
                    continuation.resume(throwing: terminalError ?? ADSPError.connectionClosed)
                    return
                }
                if stateMachine.inFlightAttention == nil {
                    do {
                        let now = ContinuousClock.now
                        let actions = try stateMachine.sendAttention(message)
                        inFlightAttentionWaiter = ADSPInFlightAttentionWaiter(id: waiterID, continuation: continuation)
                        attentionDeadline = now.advanced(by: configuration.attentionRetransmitInterval)
                        rescheduleTimer(now: now)
                        Task { await self.executeActions(actions, now: now) }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } else {
                    // Stop-and-wait (p. 12-21): queue until the in-flight Attention is ACKed.
                    queuedAttentionWaiters.append(ADSPPendingAttention(id: waiterID, message: message, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelAttentionWaiter(id: waiterID) }
        }
    }

    // MARK: - Public Forward Reset API

    /// Issue a Forward Reset (`0x86`), discarding all unsent and unacknowledged outbound
    /// bytes and instructing the remote peer to purge undelivered receive data, then
    /// suspend until a valid Forward Reset Acknowledgment (`0x87`) arrives
    /// ("Forward resets", pp. 12-9–12-10).
    ///
    /// Any pending ``flush()`` waiters whose queued data is discarded fail immediately with
    /// ``ADSPError/forwardReset``.
    public func forwardReset() async throws {
        guard stateMachine.state == .open else {
            throw terminalError ?? ADSPError.connectionClosed
        }

        // Fail any pending flush() waiters whose unacknowledged/unsent data is about to be
        // discarded by Forward Reset so they never hang or falsely complete on later writes.
        let discardedFlushes = flushWaiters
        flushWaiters.removeAll()
        for w in discardedFlushes {
            w.continuation.resume(throwing: ADSPError.forwardReset)
        }

        let now = ContinuousClock.now
        let actions = stateMachine.initiateForwardReset()
        forwardResetDeadline = now.advanced(by: configuration.forwardResetRetransmitInterval)
        retransmitDeadline = nil
        rttMeasurement = nil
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

    /// Close the ADSP connection ("Connection closing", pp. 12-38–12-39).
    ///
    /// - Parameter abort: When `false` (default), waits for outstanding outbound bytes to be acknowledged before
    ///   transmitting `CloseAdvice (0x85)`. After `configuration.closeDrainTimeout` without any progress, or two
    ///   minutes in all, the rest is lost.
    ///   When `true`, sends `CloseAdvice (0x85)` immediately and tears down.
    public func close(abort: Bool = false) async {
        let now = ContinuousClock.now
        let actions = stateMachine.initiateClose(abort: abort)
        if stateMachine.state == .closing {
            closeDrainLimit = closeDrainLimit ?? now.advanced(by: .seconds(120))
            closeDrainDeadline = closeDrainDeadline ?? now.advanced(by: configuration.closeDrainTimeout)
            if stateMachine.needsRetransmitTimer && retransmitDeadline == nil {
                retransmitDeadline = now.advanced(by: stateMachine.currentRetransmitInterval)
            }
        }
        await executeActions(actions, now: now)
        rescheduleTimer(now: now)

        // Wait for graceful drain to finish or hit `closeDrainDeadline`. Callers also close in a task that was
        // cancelled, where a sleep returns at once, so the wait has a task of its own.
        if stateMachine.state == .closing {
            await Task { await waitForDrain() }.value
        }
    }

    private func waitForDrain() async {
        while stateMachine.state == .closing {
            await endDrainIfDue(now: .now)
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private func endDrainIfDue(now: ContinuousClock.Instant) async {
        guard let deadline = closeDrainDeadline, now >= deadline else { return }
        closeDrainDeadline = nil
        guard stateMachine.state == .closing else { return }
        if stateMachine.hasUnackedSendData || stateMachine.hasUnsentSendData {
            adspLogger.warning("ADSP connection closed although its peer had not confirmed all data")
        }
        await executeActions(stateMachine.forceClose(error: nil), now: now)
    }

    // MARK: - Reader & Timer Loops

    /// Spawn the background DDP read loop when backed by `.ownedIO`.
    private func startReaderIfNeeded() {
        guard readerTask == nil else { return }
        guard case .ownedIO(let io, let expectedSocket, _, _) = transport else { return }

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
                // Require destination socket match so shared/raw AppleTalkDatagramIO
                // implementations cannot leak another socket's traffic into this connection.
                guard datagram.destinationSocket == expectedSocket else { continue }
                // Filter strictly to DDP type 7 (ADSP; "Packet format", p. 12-12).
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

    /// Schedule a single deadline-driven `ContinuousClock` wakeup for the earliest active
    /// protocol timer (no busy polling; WASI-safe).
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

        // Reuse the existing sleeper if it will already wake at or before `earliest`.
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

    /// Dispatch any protocol timers whose deadlines have passed, then re-arm the next earliest timer.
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
            // Karn's algorithm: discard in-flight RTT measurement upon retransmission so
            // ambiguous ACKs never corrupt SRTT/RTTVAR (.DSP FUN_000019a4, OTLib$adsp FUN_10002b8c).
            rttMeasurement = nil
            let actions = stateMachine.onRetransmitTimerExpired()
            retransmitDeadline = stateMachine.needsRetransmitTimer ? now.advanced(by: stateMachine.currentRetransmitInterval) : nil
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

        await endDrainIfDue(now: now)

        rescheduleTimer(now: now)
    }

    // MARK: - Action Execution

    /// Execute the ordered side-effect list emitted by ``ADSPStateMachine``.
    private func executeActions(_ actions: [ADSPAction], now: ContinuousClock.Instant) async {
        for action in actions {
            switch action {
            case .send(let packet, let destination):
                await transmitPacket(packet, to: destination)

            case .opened:
                openDeadline = nil
                // Start the 30 s connection probe timer upon opening (p. 12-5).
                probeDeadline = now.advanced(by: configuration.probeInterval)
                let waiters = openWaiters
                openWaiters.removeAll()
                for w in waiters { w.resume() }

            case .dataAvailable:
                await drainReceiveWaiters(now: now)

            case .sendSpaceAvailable:
                resumeSendSpaceAndFlushWaiters()

            case .attentionReceived:
                drainAttentionReceiveWaiters()

            case .attentionAcknowledged:
                attentionDeadline = nil
                let waiter = inFlightAttentionWaiter
                inFlightAttentionWaiter = nil
                waiter?.continuation.resume()
                // Advance to the next queued Attention message under stop-and-wait (p. 12-21).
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

    /// Encode and send a single ADSP packet over DDP type 7.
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

    private func drainAttentionReceiveWaiters() {
        while !attentionReceiveWaiters.isEmpty && stateMachine.hasReadableAttention {
            let waiter = attentionReceiveWaiters.removeFirst()
            let msg = stateMachine.consumeReceivedAttention()
            waiter.continuation.resume(returning: msg)
        }
    }

    private func resumeSendSpaceAndFlushWaiters() {
        if !sendSpaceWaiters.isEmpty {
            // Only wake waiters whose required sequence units actually fit (or when queue is empty)
            // so partial buffer availability never causes a tight busy-spin loop.
            var remaining: [ADSPSendSpaceWaiter] = []
            for w in sendSpaceWaiters {
                if canEnqueueSendUnits(w.requiredUnits) {
                    w.continuation.resume()
                } else {
                    remaining.append(w)
                }
            }
            sendSpaceWaiters = remaining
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
            inFlightAttentionWaiter = ADSPInFlightAttentionWaiter(id: next.id, continuation: next.continuation)
            attentionDeadline = now.advanced(by: configuration.attentionRetransmitInterval)
            await executeActions(actions, now: now)
        } catch {
            next.continuation.resume(throwing: error)
        }
    }

    /// Tear down timers, fail pending outbound/open waiters, drain buffered inbound data
    /// before delivering EOF/error to readers, finish AsyncStreams, and release transport resources.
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
        rttMeasurement = nil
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
            attnWaiter.continuation.resume(throwing: closeErr)
        }
        let qAttn = queuedAttentionWaiters
        queuedAttentionWaiters.removeAll()
        for w in qAttn { w.continuation.resume(throwing: closeErr) }

        let rResetWaiters = forwardResetWaiters
        forwardResetWaiters.removeAll()
        for w in rResetWaiters { w.resume(throwing: closeErr) }

        // Deliver any already-buffered in-order bytes and attentions before signaling EOF/error.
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

        drainAttentionReceiveWaiters()
        let aRecvWaiters = attentionReceiveWaiters
        attentionReceiveWaiters.removeAll()
        for w in aRecvWaiters {
            w.continuation.resume(returning: nil)
        }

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

    private func waitForSendSpace(requiredUnits: Int) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if stateMachine.state != .open {
                    continuation.resume(throwing: terminalError ?? ADSPError.connectionClosed)
                } else if canEnqueueSendUnits(requiredUnits) {
                    continuation.resume()
                } else {
                    sendSpaceWaiters.append(
                        ADSPSendSpaceWaiter(id: waiterID, requiredUnits: requiredUnits, continuation: continuation)
                    )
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

    private func cancelAttentionReceiveWaiter(id: UUID) {
        if let idx = attentionReceiveWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = attentionReceiveWaiters.remove(at: idx)
            waiter.continuation.resume(returning: nil)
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

    private func cancelAttentionWaiter(id: UUID) {
        // If this caller's Attention message is already in flight on the wire, resume the
        // caller immediately with CancellationError while keeping `stateMachine.inFlightAttention`
        // and its retransmit timer intact until the peer acknowledges or the connection closes
        // (preserving Chapter 12 p. 12-21 stop-and-wait sequencing).
        if let active = inFlightAttentionWaiter, active.id == id {
            inFlightAttentionWaiter = nil
            active.continuation.resume(throwing: CancellationError())
            return
        }
        if let idx = queuedAttentionWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = queuedAttentionWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }
}
