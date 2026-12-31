// ADSPStateMachine.swift
// AppleTalkCore
//
// Pure, deterministic state machine for an ADSP connection end implementing
// *Inside AppleTalk, Second Edition* (1990), Chapter 12 ("AppleTalk Data
// Stream Protocol", pp. 12-1–12-39):
// - 3-way open, simultaneous open, alternate-socket handoff, address filters,
//   duplicate open recovery, and Open Denial (pp. 12-22–12-38, Figs. 12-8–12-19)
// - Reliable ordered byte stream with EOM consuming 1 sequence unit (pp. 12-6–12-9)
// - 32-bit modular sequence wraparound & non-shrinking sliding windows (pp. 12-7–12-11)
// - In-window out-of-order reassembly, overlap trimming, and Retransmit Advice (pp. 12-7, 12-15)
// - Out-of-band stop-and-wait Attention messages (pp. 12-19–12-22, Fig. 12-7)
// - Forward Reset & Forward Reset Ack (pp. 12-9–12-10, 12-14–12-15)
// - Connection probe timer & sequenced Close Connection Advice (pp. 12-5, 12-18–12-19, 12-38–12-39)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Lifecycle state of an ADSP connection end (*Inside AppleTalk, Second Edition*,
/// Ch. 12, "Connection states", p. 12-5; "Connection opening", pp. 12-22–12-34;
/// "Connection closing", pp. 12-38–12-39).
public enum ADSPConnectionState: Equatable, Sendable, CustomStringConvertible {
    /// Not established / terminated (initial state before open or final state after close).
    case closed
    /// Active opener sent `OpenReq (0x81)` and awaits `OpenReqAck (0x83)` or simultaneous
    /// `OpenReq` (Fig. 12-8 p. 12-25, Fig. 12-9 p. 12-26).
    case openingActive
    /// Passive listener accepted `OpenReq (0x81)`, sent `OpenReqAck (0x83)`, and awaits
    /// `OpenAck (0x82)` (Fig. 12-8 p. 12-25).
    case openingPassive
    /// Simultaneous opener received peer's `OpenReq (0x81)`, replied with `OpenAck (0x82)`,
    /// and awaits peer's `OpenAck` or `OpenReqAck` (Fig. 12-9 p. 12-26, Fig. 12-13 p. 12-31).
    case openingSimultaneous
    /// Connection is established and open for full-duplex data and Attention transfer (p. 12-5).
    case open
    /// Local client requested a graceful close; draining unacknowledged send data before
    /// transmitting `CloseAdvice (0x85)` ("Connection closing", pp. 12-38–12-39).
    case closing

    public var description: String {
        switch self {
        case .closed: "closed"
        case .openingActive: "openingActive"
        case .openingPassive: "openingPassive"
        case .openingSimultaneous: "openingSimultaneous"
        case .open: "open"
        case .closing: "closing"
        }
    }
}

/// A contiguous chunk delivered from the ordered ADSP receive stream ("ADSP messages",
/// p. 12-9).
public struct ADSPReceivedData: Equatable, Sendable {
    /// In-order client bytes delivered to the caller (may be empty if `eom == true`
    /// for a standalone zero-byte EOM-only packet, p. 12-9).
    public let data: Data

    /// `true` if this chunk terminates a logical ADSP client message (`EOM` bit `0x20`).
    public let eom: Bool

    /// Initialize a received stream chunk.
    public init(data: Data, eom: Bool) {
        self.data = data
        self.eom = eom
    }
}

/// Side effects emitted by ``ADSPStateMachine`` transitions for the enclosing transport
/// actor (``ADSPConnection``) to execute.
public enum ADSPAction: Equatable, Sendable {
    /// Encode and transmit `packet` as a DDP type 7 datagram to `to`.
    case send(packet: ADSPPacket, to: AppleTalkAddress)
    /// Connection handshake completed and state transitioned to ``ADSPConnectionState/open``.
    case opened
    /// New contiguous in-order data or an EOM marker is ready for ``ADSPStateMachine/consumeReceived(maxBytes:)``.
    case dataAvailable
    /// Outbound send buffer space freed or unacknowledged data advanced (`FirstRtmtSeq` / `SendWdwSeq`).
    case sendSpaceAvailable
    /// An in-order out-of-band Attention message was accepted from the peer ("Attention messages", p. 12-21).
    case attentionReceived(ADSPAttentionMessage)
    /// Our outstanding Attention message was acknowledged by the peer (`PktAttnRecvSeq == AttnSendSeq + 1`, p. 12-21).
    case attentionAcknowledged
    /// A valid Forward Reset (`0x86`) was accepted and unread receive bytes were purged ("Forward resets", p. 12-10).
    case forwardResetReceived
    /// A valid Forward Reset Acknowledgment (`0x87`) completed our pending Forward Reset (p. 12-10).
    case forwardResetAcknowledged
    /// Connection transitioned to ``ADSPConnectionState/closed`` (`nil` for clean close / peer `CloseAdvice`).
    case closed(ADSPError?)
}

/// Pure, value-type state machine for one ADSP connection end (*Inside AppleTalk,
/// Second Edition*, Ch. 12, "Summary of sequencing variables", pp. 12-10–12-11,
/// Fig. 12-1 p. 12-11; full connection-state table p. 12-22).
///
/// Separating the protocol state machine from async I/O and wall-clock timers keeps all
/// wire transitions, modular sequence arithmetic, sliding-window invariants, out-of-order
/// reassembly, Forward Reset, and Attention stop-and-wait behavior 100% deterministic and
/// directly unit-testable.
public struct ADSPStateMachine: Sendable {
    // MARK: Nested Buffer Types

    /// An entry in the outbound send queue spanning `[seq, seq + data.count + (eom ? 1 : 0))`.
    private struct SendSegment: Sendable {
        var seq: UInt32
        var data: Data
        var eom: Bool

        /// Total sequence units occupied (EOM consumes 1 virtual byte per "ADSP messages", p. 12-9).
        var seqLength: UInt32 {
            UInt32(data.count) &+ (eom ? 1 : 0)
        }

        var endSeq: UInt32 {
            seq &+ seqLength
        }
    }

    /// A contiguous, in-order chunk waiting in the receive queue for application reads.
    private struct ReceivedSegment: Sendable {
        var data: Data
        var eom: Bool

        /// Sequence units held in the receive buffer (`data.count + 1` when EOM is set, p. 12-9).
        var seqLength: Int {
            data.count + (eom ? 1 : 0)
        }
    }

    /// An early out-of-order data segment buffered within `[recvSeq, recvSeq + recvWindow)`
    /// ("Sequence numbers" — optional in-window data acceptance, p. 12-7).
    private struct OutOfOrderSegment: Sendable {
        var seq: UInt32
        var data: Data
        var eom: Bool

        var seqLength: UInt32 {
            UInt32(data.count) &+ (eom ? 1 : 0)
        }

        var endSeq: UInt32 {
            seq &+ seqLength
        }
    }

    // MARK: Identity & Configuration

    /// Local non-zero ADSP connection ID (`LocConnID`, `1...0xFFFF`; "Connection identifiers", p. 12-6).
    public let localConnID: UInt16

    /// Timing and buffer limits for this connection end.
    public let configuration: ADSPConfiguration

    /// Current lifecycle state of this connection end.
    public private(set) var state: ADSPConnectionState = .closed

    /// Peer's AppleTalk internet socket address (`RemAddr`, p. 12-22). May be updated on
    /// active open if a connection-listening socket hands off to an alternate socket (Fig. 12-17, p. 12-36).
    public private(set) var remoteAddress: AppleTalkAddress?

    /// Peer's ADSP connection ID (`RemConnID`, p. 12-22; `0` until established).
    public private(set) var remoteConnID: UInt16 = ADSPConstants.unknownConnID

    /// Optional address filter checked against the responder's source address on active open
    /// ("Connection-opening filters", Fig. 12-19 pp. 12-37–12-38).
    public private(set) var addressFilter: AppleTalkAddress?

    // MARK: Data-Stream Sequencing ("Summary of sequencing variables", pp. 12-10–12-11, Fig. 12-1)

    /// `SendSeq`: sequence number of the next never-yet-transmitted byte/EOM (p. 12-11).
    public private(set) var sendSeq: UInt32

    /// `FirstRtmtSeq`: sequence number of the oldest unacknowledged byte/EOM in the send queue (p. 12-11).
    public private(set) var firstRtmtSeq: UInt32

    /// Sequence number at the tail of the local send queue (next byte/EOM to be enqueued).
    public private(set) var nextEnqueueSeq: UInt32

    /// Exclusive upper bound of the remote peer's advertised receive window (`SendWdwSeq + 1`,
    /// where `SendWdwSeq = PktNextRecvSeq + PktRecvWdw - 1` mod `2^32`; "Flow control and
    /// windows", p. 12-9). Storing the exclusive end avoids underflow when `PktNextRecvSeq == 0`
    /// and `PktRecvWdw == 0`.
    public private(set) var sendWindowEnd: UInt32

    /// `RecvSeq`: sequence number of the next in-order byte/EOM expected from the remote peer (p. 12-11).
    public private(set) var recvSeq: UInt32

    /// `RecvWdw`: current free space in the local receive buffer (`0...65535`), advertised
    /// in every outgoing Data and Control packet ("Flow control and windows", p. 12-9).
    public var recvWindow: UInt16 {
        let free = Int(configuration.receiveBufferSize) - deliveredSeqCount
        return UInt16(max(0, min(Int(UInt16.max), free)))
    }

    /// Right edge (`recvSeq + recvWindow`) last advertised to the peer, used to trigger
    /// unsolicited window-update ACKs when application reads reopen the receive buffer.
    private var lastAdvertisedWindowEnd: UInt32

    // MARK: Attention Sequencing ("Attention messages", pp. 12-19–12-22)

    /// `AttnSendSeq`: 32-bit sequence number of the next/in-flight outbound Attention message (p. 12-21).
    public private(set) var attnSendSeq: UInt32

    /// `AttnRecvSeq`: 32-bit sequence number of the next expected inbound Attention message (p. 12-21).
    public private(set) var attnRecvSeq: UInt32

    /// Currently unacknowledged outbound Attention message, if any (stop-and-wait: at most 1
    /// outstanding per direction; "Attention messages", p. 12-21).
    public private(set) var inFlightAttention: ADSPAttentionMessage?

    // MARK: Forward Reset & Close Tracking

    /// `PktFirstByteSeq` of a pending outbound Forward Reset awaiting `ForwardResetAck (0x87)`
    /// ("Forward resets", p. 12-10). Outbound data transmission pauses while non-nil.
    public private(set) var pendingForwardResetSeq: UInt32?

    /// `true` once a properly sequenced Close Connection Advice (`0x85`) has been accepted
    /// from the remote peer ("Connection closing", p. 12-39).
    public private(set) var isPeerClosed: Bool = false

    /// Deferred `CloseAdvice` sequence number buffered when `CloseAdvice` arrives ahead of
    /// delayed in-flight data packets ("Connection closing", p. 12-39).
    private var pendingPeerCloseSeq: UInt32?

    // MARK: Timers, RTT Estimation & Adaptive Congestion Control

    /// Remaining open-handshake retries before emitting ``ADSPError/openTimedOut`` (p. 12-30).
    public private(set) var openRetriesRemaining: Int = 0

    /// Consecutive probe-timer expirations without receiving any packet from the peer
    /// ("Half-open connections and the connection timer", p. 12-5; Figs. 12-5 & 12-6).
    public private(set) var probeMissedCount: Int = 0

    /// Consecutive out-of-order Data packets received since the last in-order advance or
    /// Retransmit Advice emission ("Control packets", p. 12-15; `.DSP` `FUN_0000238e`: `badSeqMax = 3`).
    private var consecutiveOutOfOrderCount: Int = 0

    /// Current adaptive data retransmission timeout (`RTO`), initialized to
    /// `configuration.retransmitInterval` (`5.0 s` default per `.DSP` `FUN_0000238e`),
    /// updated by Jacobson SRTT/RTTVAR estimation (`.DSP` `FUN_000019a4`, `OTLib$adsp`
    /// `CD30:30` `FUN_10002b8c`) and doubled on timeout backoff.
    public private(set) var currentRetransmitInterval: Duration

    /// Smoothed round-trip time estimate (`SRTT`, alpha = 1/8) per `.DSP` `FUN_000019a4`
    /// and `OTLib$adsp` `CD30:30` `FUN_10002b8c`. `nil` until the first unambiguous ACK sample.
    public private(set) var smoothedRTT: Duration?

    /// Round-trip time mean deviation (`RTTVAR`, beta = 1/4) per `.DSP` `FUN_000019a4`
    /// and `OTLib$adsp` `CD30:30` `FUN_10002b8c`. `nil` until the first unambiguous ACK sample.
    public private(set) var rttVariance: Duration?

    /// Adaptive congestion window (`cwnd`, in ADSP data packets). Starts at
    /// `configuration.initialCongestionWindowPackets` (`1`), grows by `+1` per cleanly
    /// acknowledged full burst up to `configuration.maxCongestionWindowPackets` (`50`),
    /// and halves (floor `1`) on retransmit timeout (`.DSP` `FUN_000019a4`, `OTLib$adsp`
    /// `CD30:30` `FUN_10002b8c` lines 1551–1555).
    public private(set) var congestionWindowPackets: Int

    /// Exclusive end sequence numbers of currently unacknowledged packets in flight,
    /// used to enforce `congestionWindowPackets` and detect clean full-burst ACKs.
    private var inFlightPacketEndSeqs: [UInt32] = []

    /// `true` if any retransmission occurred during the current in-flight burst (suppresses
    /// `cwnd` growth until all retransmitted packets drain; `OTLib$adsp` `FUN_10002b8c` bit 8).
    private var hadRetransmitInCurrentFlight: Bool = false

    /// Set from a retransmit timeout until everything sent before it is acknowledged: `end` is
    /// `SendSeq` at the timeout, `next` the first byte not yet sent again.
    ///
    /// Nothing else reports the rest of a burst loss. What the peer gets of the retransmission is
    /// in order, so it sends no Retransmit Advice (p. 12-15).
    private var lossRecovery: (next: UInt32, end: UInt32)?

    /// Data sent before a retransmit timeout is still being repeated.
    var isRecoveringFromLoss: Bool { lossRecovery != nil }

    // MARK: Queues

    private var sendQueue: [SendSegment] = []
    private var deliveredQueue: [ReceivedSegment] = []
    private var deliveredSeqCount: Int = 0
    private var outOfOrderBuffer: [OutOfOrderSegment] = []
    /// Bounded queue of accepted inbound Attention messages awaiting application reads
    /// ("Attention messages", p. 12-21).
    private var attentionReceiveQueue: [ADSPAttentionMessage] = []

    /// Cap on buffered out-of-order segments to bound memory under packet-flood attacks.
    private static let maxOutOfOrderSegments = 128
    /// Cap on packets emitted in one retransmission tick to avoid burst congestion.
    private static let maxRetransmitBurstPackets = 8

    // MARK: Computed Inspection Properties

    /// Total sequence units currently buffered in the send queue (unacknowledged + unsent).
    public var queuedSendCount: Int {
        Int(nextEnqueueSeq &- firstRtmtSeq)
    }

    /// `true` if sent bytes/EOMs in `[FirstRtmtSeq, SendSeq)` are still awaiting acknowledgment.
    public var hasUnackedSendData: Bool {
        firstRtmtSeq != sendSeq
    }

    /// `true` if queued bytes/EOMs in `[SendSeq, nextEnqueueSeq)` have not yet been sent
    /// (typically waiting on remote receive window space or Forward Reset completion).
    public var hasUnsentSendData: Bool {
        sendSeq != nextEnqueueSeq
    }

    /// `true` if all enqueued send data has been transmitted and acknowledged (`FirstRtmtSeq == nextEnqueueSeq`).
    public var isSendQueueEmpty: Bool {
        firstRtmtSeq == nextEnqueueSeq
    }

    /// `true` if unread bytes or an EOM marker are available for ``consumeReceived(maxBytes:)``.
    public var hasReadableData: Bool {
        !deliveredQueue.isEmpty
    }

    /// `true` if at least one accepted inbound Attention message is buffered for
    /// ``consumeReceivedAttention()``.
    public var hasReadableAttention: Bool {
        !attentionReceiveQueue.isEmpty
    }

    /// Number of unread inbound Attention messages currently buffered locally.
    public var bufferedAttentionCount: Int {
        attentionReceiveQueue.count
    }

    /// `true` when the data retransmit / zero-window probe timer should be scheduled.
    public var needsRetransmitTimer: Bool {
        (state == .open || state == .closing)
            && pendingForwardResetSeq == nil
            && (hasUnackedSendData || hasUnsentSendData)
    }

    /// `true` when the open-handshake retry timer should be scheduled.
    public var needsOpenTimer: Bool {
        switch state {
        case .openingActive, .openingPassive, .openingSimultaneous:
            return true
        case .closed, .open, .closing:
            return false
        }
    }

    /// `true` when the 30 s connection probe timer should be scheduled (p. 12-5).
    public var needsProbeTimer: Bool {
        state == .open || state == .closing
    }

    /// `true` when the Attention retransmit timer should be scheduled (p. 12-21).
    public var needsAttentionTimer: Bool {
        (state == .open || state == .closing) && inFlightAttention != nil
    }

    /// `true` when the Forward Reset retransmit timer should be scheduled (p. 12-10).
    public var needsForwardResetTimer: Bool {
        state == .open && pendingForwardResetSeq != nil
    }

    // MARK: Initialization

    /// Initialize a closed ADSP connection end with the given non-zero `localConnID`.
    ///
    /// Initial sequence numbers default to `0` per Chapter 12 ("Sequence numbers", p. 12-7;
    /// "Attention messages", p. 12-21) and may be overridden for wraparound testing.
    public init(
        localConnID: UInt16,
        configuration: ADSPConfiguration = .standard,
        initialSendSeq: UInt32 = 0,
        initialRecvSeq: UInt32 = 0,
        initialAttnSendSeq: UInt32 = 0,
        initialAttnRecvSeq: UInt32 = 0
    ) {
        // ConnID 0 is reserved as "unknown" ("Connection identifiers", p. 12-6).
        precondition(localConnID != ADSPConstants.unknownConnID, "ADSP localConnID must be non-zero (1...65535)")
        self.localConnID = localConnID
        self.configuration = configuration
        self.sendSeq = initialSendSeq
        self.firstRtmtSeq = initialSendSeq
        self.nextEnqueueSeq = initialSendSeq
        self.sendWindowEnd = initialSendSeq
        self.recvSeq = initialRecvSeq
        self.lastAdvertisedWindowEnd = initialRecvSeq &+ UInt32(configuration.receiveBufferSize)
        self.attnSendSeq = initialAttnSendSeq
        self.attnRecvSeq = initialAttnRecvSeq
        self.currentRetransmitInterval = configuration.retransmitInterval
        self.congestionWindowPackets = configuration.initialCongestionWindowPackets
    }

    /// Update Jacobson `SRTT` / `RTTVAR` and recompute ``currentRetransmitInterval`` from an
    /// unambiguous round-trip measurement `sample` (Karn's algorithm: callers must only supply
    /// samples for segments that were not retransmitted).
    ///
    /// Matches Classic Mac OS System 7.6.1 `.DSP` (`DRVR:126`, `FUN_000019a4`) and Open Transport
    /// 1.1.2 `OTLib$adsp` (`CD30:30`, `FUN_10002b8c`):
    /// - `err = sample - srtt`
    /// - `srtt = srtt + err / 8` (`7/8 * srtt + 1/8 * sample`)
    /// - `rttvar = min(srtt, rttvar + (|err| - rttvar) / 4)` (`3/4 * rttvar + 1/4 * |err|`)
    /// - `rto = clamp(srtt + 2 * rttvar, minRetransmitInterval, maxRetransmitInterval)`
    public mutating func recordRTTSample(_ sample: Duration) {
        let sampleNs = max(0.0, Self.durationToNanoseconds(sample))
        let newSRTTNs: Double
        let newRTTVarNs: Double

        if let prevSRTT = smoothedRTT, let prevVar = rttVariance {
            let srttNs = Self.durationToNanoseconds(prevSRTT)
            let varNs = Self.durationToNanoseconds(prevVar)
            let diff = sampleNs - srttNs
            let updatedSRTT = max(0.0, srttNs + diff / 8.0)
            let absDiff = diff < 0 ? -diff : diff
            let updatedVar = max(0.0, varNs + (absDiff - varNs) / 4.0)
            // OTLib$adsp FUN_10002b8c (lines 1437-1439): clamp variance to <= srtt.
            newSRTTNs = updatedSRTT
            newRTTVarNs = min(updatedSRTT, updatedVar)
        } else {
            // First unambiguous RTT measurement seeds srtt = sample, rttvar = sample / 2.
            newSRTTNs = sampleNs
            newRTTVarNs = sampleNs / 2.0
        }

        smoothedRTT = Self.nanosecondsToDuration(newSRTTNs)
        rttVariance = Self.nanosecondsToDuration(newRTTVarNs)

        // OTLib$adsp FUN_10002b8c (line 1440): RTO = srtt + 2 * rttvar, clamped to [minRTO, maxRTO].
        let minNs = Self.durationToNanoseconds(configuration.minRetransmitInterval)
        let maxNs = Self.durationToNanoseconds(configuration.maxRetransmitInterval)
        let rawRTONs = newSRTTNs + 2.0 * newRTTVarNs
        let clampedNs = min(maxNs, max(minNs, rawRTONs))
        currentRetransmitInterval = Self.nanosecondsToDuration(clampedNs)
    }

    private static func durationToNanoseconds(_ duration: Duration) -> Double {
        let (sec, atto) = duration.components
        return Double(sec) * 1_000_000_000.0 + Double(atto) / 1_000_000_000.0
    }

    private static func nanosecondsToDuration(_ ns: Double) -> Duration {
        guard ns.isFinite && ns > 0 else { return .zero }
        let clamped = min(ns, Double(Int64.max / 2))
        return .nanoseconds(Int64(clamped.rounded()))
    }

    // MARK: - Open Handshake API

    /// Start an active 3-way open handshake by sending `OpenReq (0x81)` to `destination`
    /// ("Connection-opening dialog", pp. 12-24–12-25, Fig. 12-8 p. 12-25).
    public mutating func initiateOpen(
        to destination: AppleTalkAddress,
        addressFilter: AppleTalkAddress? = nil
    ) -> [ADSPAction] {
        guard state == .closed else { return [] }
        self.remoteAddress = destination
        self.remoteConnID = ADSPConstants.unknownConnID
        self.addressFilter = addressFilter
        self.state = .openingActive
        self.openRetriesRemaining = configuration.maxOpenRetries
        self.probeMissedCount = 0

        // Initial OpenReq sets Destination ConnID = 0 because RemConnID is not yet known (table p. 12-28).
        let pkt = makeOpenPacket(code: .openRequest, dstConnID: ADSPConstants.unknownConnID, firstByteSeq: sendSeq)
        return [.send(packet: pkt, to: destination)]
    }

    /// Accept an incoming `OpenReq (0x81)` on a passive connection end, replying with
    /// `OpenReqAck (0x83)` (Fig. 12-8 p. 12-25) or `OpenDenial (0x84)` on incompatible
    /// protocol version ("Open-connection Control packet format", p. 12-28).
    public mutating func acceptOpenRequest(
        _ packet: ADSPPacket,
        from source: AppleTalkAddress
    ) -> [ADSPAction] {
        guard state == .closed,
              packet.header.descriptor.controlCode == .openRequest,
              case .open(let params) = packet.body,
              packet.header.sourceConnID != ADSPConstants.unknownConnID else {
            return []
        }

        // Only ADSP version 0x0100 is defined; incompatible versions must be denied (p. 12-28).
        guard params.version == ADSPConstants.protocolVersion else {
            let denial = ADSPPacket.openDenial(destinationConnID: packet.header.sourceConnID)
            return [.send(packet: denial, to: source), .closed(.versionMismatch(params.version))]
        }

        establishRemoteParameters(from: packet.header, openParameters: params, source: source)
        self.state = .openingPassive
        self.openRetriesRemaining = configuration.maxOpenRetries
        self.probeMissedCount = 0

        let reply = makeOpenPacket(code: .openRequestAndAck, dstConnID: remoteConnID, firstByteSeq: sendSeq)
        return [.send(packet: reply, to: source)]
    }

    /// Open a connection end directly using parameters exchanged outside ADSP
    /// ("Connection opening outside of ADSP", pp. 12-34–12-35; note p. 12-23).
    public mutating func openOutOfBand(
        remoteAddress: AppleTalkAddress,
        remoteConnID: UInt16,
        remoteRecvSeq: UInt32,
        remoteRecvWindow: UInt16,
        remoteAttnRecvSeq: UInt32
    ) {
        self.remoteAddress = remoteAddress
        self.remoteConnID = remoteConnID
        self.sendSeq = remoteRecvSeq
        self.firstRtmtSeq = remoteRecvSeq
        self.nextEnqueueSeq = remoteRecvSeq
        self.sendWindowEnd = remoteRecvSeq &+ UInt32(remoteRecvWindow)
        self.attnSendSeq = remoteAttnRecvSeq
        self.state = .open
        self.probeMissedCount = 0
    }

    // MARK: - Data Stream API

    /// Enqueue client bytes (and optional EOM) for reliable ordered transmission, emitting
    /// any Data packets permitted by the peer's current send window ("Data flow", pp. 12-6–12-9).
    public mutating func enqueueSend(_ data: Data, eom: Bool = false) -> [ADSPAction] {
        guard state == .open else { return [] }
        guard !data.isEmpty || eom else { return [] }

        // Per "ADSP messages" (p. 12-9), EOM behaves as a virtual byte occupying 1 sequence unit.
        sendQueue.append(SendSegment(seq: nextEnqueueSeq, data: data, eom: eom))
        nextEnqueueSeq &+= UInt32(data.count) &+ (eom ? 1 : 0)

        return flushUnsentData()
    }

    /// Consume up to `maxBytes` of contiguous in-order received bytes, stopping at an
    /// EOM message boundary ("ADSP messages", p. 12-9).
    ///
    /// Returns `nil` when no data or EOM marker is currently buffered. Also returns an
    /// unsolicited `Ack (0x80)` action whenever freeing buffer space significantly reopens
    /// `RecvWdw` ("Flow control and windows", pp. 12-8–12-9).
    public mutating func consumeReceived(maxBytes: Int) -> (chunk: ADSPReceivedData?, actions: [ADSPAction]) {
        guard maxBytes > 0, !deliveredQueue.isEmpty else {
            return (nil, [])
        }

        let oldWindow = recvWindow
        var collected = Data()
        var sawEOM = false

        while !deliveredQueue.isEmpty && !sawEOM {
            var first = deliveredQueue[0]
            if first.data.isEmpty && first.eom {
                // Standalone zero-byte EOM packet (p. 12-9): consumes 0 payload bytes
                // (1 sequence unit in `deliveredSeqCount`) and terminates the message cleanly
                // even when `collected.count == maxBytes`.
                deliveredQueue.removeFirst()
                deliveredSeqCount -= 1
                sawEOM = true
                break
            }

            let remaining = maxBytes - collected.count
            if remaining == 0 {
                break
            }

            if first.data.count <= remaining {
                collected.append(first.data)
                deliveredQueue.removeFirst()
                deliveredSeqCount -= first.seqLength
                if first.eom {
                    sawEOM = true
                }
            } else {
                // Partial read: split data and keep any EOM marker attached to the unread suffix.
                let splitIdx = first.data.startIndex + remaining
                collected.append(first.data[first.data.startIndex..<splitIdx])
                first.data = Data(first.data[splitIdx..<first.data.endIndex])
                deliveredQueue[0] = first
                deliveredSeqCount -= remaining
                break
            }
        }

        // Send an unsolicited Ack (0x80) when freeing buffer space opens a tight/zero window
        // or advances the advertised right edge by at least one max segment (or half buffer),
        // preventing sender stalls without generating an ACK on every small read (p. 12-9).
        var actions: [ADSPAction] = []
        if (state == .open || state == .closing), let dest = remoteAddress {
            let newWindow = recvWindow
            if newWindow > oldWindow {
                let currentRightEdge = recvSeq &+ UInt32(newWindow)
                let windowGain = ADSPSequence.distance(from: lastAdvertisedWindowEnd, to: currentRightEdge)
                let reopenThreshold = min(ADSPConstants.maxDataPayloadSize, max(1, Int(configuration.receiveBufferSize) / 2))
                let wasTight = oldWindow < min(UInt16(ADSPConstants.maxDataPayloadSize), configuration.receiveBufferSize)
                if wasTight || windowGain >= reopenThreshold {
                    actions.append(.send(packet: makeControlPacket(.probeOrAck, ackRequest: false), to: dest))
                }
            }
        }

        return (ADSPReceivedData(data: collected, eom: sawEOM), actions)
    }

    // MARK: - Attention API

    /// Transmit an out-of-band Attention message (`0x50`) ("Attention messages", pp. 12-19–12-21,
    /// Fig. 12-7 p. 12-20).
    ///
    /// Enforces ADSP's stop-and-wait rule: at most one unacknowledged Attention message may be
    /// in flight at a time (p. 12-21). Independent of the data stream's receive window (`RecvWdw`).
    public mutating func sendAttention(_ message: ADSPAttentionMessage) throws -> [ADSPAction] {
        guard state == .open else {
            throw ADSPError.connectionClosed
        }
        guard message.code <= ADSPConstants.maxAttentionCode else {
            throw ADSPError.invalidAttentionCode(message.code)
        }
        guard message.data.count <= ADSPConstants.maxAttentionDataSize else {
            throw ADSPError.attentionDataTooLarge(message.data.count)
        }
        guard inFlightAttention == nil else {
            throw ADSPError.invalidState("an attention message is already awaiting acknowledgment")
        }
        guard let dest = remoteAddress else {
            throw ADSPError.connectionClosed
        }

        inFlightAttention = message
        // Descriptor 0x50 (AckReq | Attention), PktAttnRecvWdw = 0 (p. 12-12, Fig. 12-7 p. 12-20).
        let pkt = ADSPPacket.attention(
            sourceConnID: localConnID,
            attnSendSeq: attnSendSeq,
            attnRecvSeq: attnRecvSeq,
            message: message
        )
        return [.send(packet: pkt, to: dest)]
    }

    /// Consume the oldest buffered inbound Attention message, freeing a buffer slot so
    /// subsequent incoming Attention messages can be accepted and acknowledged
    /// ("Attention messages", p. 12-21).
    public mutating func consumeReceivedAttention() -> ADSPAttentionMessage? {
        guard !attentionReceiveQueue.isEmpty else { return nil }
        return attentionReceiveQueue.removeFirst()
    }

    // MARK: - Forward Reset API

    /// Initiate a Forward Reset (`0x86`) ("Forward resets", pp. 12-9–12-10).
    ///
    /// Discards all unsent and unacknowledged bytes in the local send queue, advances
    /// `FirstRtmtSeq = SendSeq`, and transmits `ForwardReset (0x86)` with
    /// `PktFirstByteSeq = SendSeq`. Outbound data is paused until a valid
    /// `ForwardResetAck (0x87)` arrives (p. 12-10).
    public mutating func initiateForwardReset() -> [ADSPAction] {
        guard state == .open, let dest = remoteAddress else { return [] }

        // Per "Forward resets" (p. 12-10): discard unsent queue, set FirstRtmtSeq = SendSeq,
        // and send Forward Reset (code 6) carrying PktFirstByteSeq = SendSeq.
        sendQueue.removeAll()
        inFlightPacketEndSeqs.removeAll()
        hadRetransmitInCurrentFlight = false
        lossRecovery = nil
        firstRtmtSeq = sendSeq
        nextEnqueueSeq = sendSeq
        pendingForwardResetSeq = sendSeq

        let pkt = makeControlPacket(.forwardReset, firstByteSeq: sendSeq, ackRequest: false)
        return [.send(packet: pkt, to: dest), .sendSpaceAvailable]
    }

    // MARK: - Close API

    /// Initiate a local connection close ("Connection closing", pp. 12-38–12-39).
    ///
    /// - When `abort == false` and unacknowledged send data remains, transitions to `.closing`
    ///   to let outstanding bytes drain before sending `CloseAdvice (0x85)`.
    /// - Otherwise immediately sends `CloseAdvice (0x85)` (or `OpenDenial` if still
    ///   `.openingPassive`) and transitions to `.closed`.
    public mutating func initiateClose(abort: Bool = false) -> [ADSPAction] {
        switch state {
        case .closed:
            return []
        case .openingActive, .openingPassive, .openingSimultaneous:
            var actions: [ADSPAction] = []
            if state == .openingPassive, remoteConnID != ADSPConstants.unknownConnID, let dest = remoteAddress {
                actions.append(.send(packet: ADSPPacket.openDenial(destinationConnID: remoteConnID), to: dest))
            }
            transitionToClosed()
            actions.append(.closed(nil))
            return actions
        case .open:
            if !abort && !isSendQueueEmpty {
                state = .closing
                return flushUnsentData()
            }
            return sendCloseAdviceAndClose(error: nil)
        case .closing:
            if abort || isSendQueueEmpty {
                return sendCloseAdviceAndClose(error: nil)
            }
            return []
        }
    }

    /// Force immediate teardown, sending `CloseAdvice (0x85)` if currently `.open` or `.closing`
    /// ("Connection closing", p. 12-39).
    public mutating func forceClose(error: ADSPError? = nil) -> [ADSPAction] {
        guard state != .closed else { return [] }
        if state == .open || state == .closing {
            return sendCloseAdviceAndClose(error: error)
        }
        transitionToClosed()
        return [.closed(error)]
    }

    // MARK: - Incoming Packet Handling

    /// Process a decoded incoming ADSP packet arriving from `source`.
    public mutating func receive(packet: ADSPPacket, from source: AppleTalkAddress) -> [ADSPAction] {
        guard state != .closed else { return [] }

        // Dispatch open-phase states separately because RemAddr/RemConnID may still be establishing.
        switch state {
        case .openingActive:
            return handleIncomingDuringOpeningActive(packet, from: source)
        case .openingPassive:
            return handleIncomingDuringOpeningPassive(packet, from: source)
        case .openingSimultaneous:
            return handleIncomingDuringOpeningSimultaneous(packet, from: source)
        case .open, .closing:
            return handleIncomingWhileOpen(packet, from: source)
        case .closed:
            return []
        }
    }

    // MARK: - Timer Expirations

    /// Handle open-handshake retry timer expiration ("Error recovery in the
    /// connection-opening dialog", pp. 12-30–12-32, Figs. 12-12, 12-13, 12-14).
    public mutating func onOpenTimerExpired() -> [ADSPAction] {
        guard needsOpenTimer, let dest = remoteAddress else { return [] }

        if openRetriesRemaining <= 0 {
            transitionToClosed()
            return [.closed(.openTimedOut)]
        }
        openRetriesRemaining -= 1

        switch state {
        case .openingActive:
            let pkt = makeOpenPacket(code: .openRequest, dstConnID: ADSPConstants.unknownConnID, firstByteSeq: sendSeq)
            return [.send(packet: pkt, to: dest)]
        case .openingPassive:
            let pkt = makeOpenPacket(code: .openRequestAndAck, dstConnID: remoteConnID, firstByteSeq: sendSeq)
            return [.send(packet: pkt, to: dest)]
        case .openingSimultaneous:
            // Per Fig. 12-13 (p. 12-31), simultaneous open retransmits OpenReqAck (0x83)
            // if our initial OpenAck (0x82) was lost before the peer acknowledged.
            let pkt = makeOpenPacket(code: .openRequestAndAck, dstConnID: remoteConnID, firstByteSeq: sendSeq)
            return [.send(packet: pkt, to: dest)]
        default:
            return []
        }
    }

    /// Handle data retransmit / zero-window probe timer expiration ("Error recovery and
    /// acknowledgments", p. 12-8; "Flow control and windows", p. 12-9; Classic `.DSP`
    /// `DRVR:126` `FUN_000019a4` & `OTLib$adsp` `CD30:30` `FUN_10002b8c`).
    ///
    /// On unacknowledged data timeout, halves `congestionWindowPackets` (floor `1`), backs off
    /// `currentRetransmitInterval` exponentially (capped at `configuration.maxRetransmitInterval`),
    /// and retransmits starting at `FirstRtmtSeq`.
    public mutating func onRetransmitTimerExpired() -> [ADSPAction] {
        guard (state == .open || state == .closing), pendingForwardResetSeq == nil, let dest = remoteAddress else {
            return []
        }

        if hasUnackedSendData {
            // Classic .DSP (FUN_000019a4): halve adaptive cwnd on timeout (floor 1) and apply
            // exponential RTO backoff clamped to maxRetransmitInterval.
            congestionWindowPackets = max(1, congestionWindowPackets / 2)
            hadRetransmitInCurrentFlight = true
            let doubledNs = Self.durationToNanoseconds(currentRetransmitInterval) * 2.0
            let maxNs = Self.durationToNanoseconds(configuration.maxRetransmitInterval)
            currentRetransmitInterval = Self.nanosecondsToDuration(min(maxNs, doubledNs))

            // Retransmit unacknowledged bytes starting at FirstRtmtSeq (p. 12-8, Fig. 12-4 p. 12-17),
            // bounded by the halved congestion window.
            let burstLimit = min(Self.maxRetransmitBurstPackets, congestionWindowPackets)
            let burst = buildRetransmitActions(from: firstRtmtSeq, to: dest, maxPackets: burstLimit)
            lossRecovery = (next: burst.end, end: sendSeq)
            return burst.actions
        }
        if hasUnsentSendData {
            // Unsent data is stalled on a zero remote receive window: send Probe (0xC0) so
            // the peer immediately replies with its current PktRecvWdw (pp. 12-9, 12-14).
            return [.send(packet: makeControlPacket(.probeOrAck, ackRequest: true), to: dest)]
        }
        return []
    }

    /// Go on with the retransmission a timeout began, now that `PktNextRecvSeq` has advanced.
    ///
    /// "Error recovery and acknowledgments" (p. 12-8) has the sender retransmit from
    /// `FirstRtmtSeq`. One timeout sends only a small burst, so each acknowledgment releases the
    /// next one. Waiting for another timeout per burst would take minutes for one lost window.
    private mutating func continueLossRecovery(to destination: AppleTalkAddress) -> [ADSPAction] {
        guard var recovery = lossRecovery else { return [] }
        guard ADSPSequence.lessThan(firstRtmtSeq, recovery.end), pendingForwardResetSeq == nil else {
            lossRecovery = nil
            return []
        }
        // An acknowledgment of part of the burst (a window update, say) releases nothing yet.
        guard ADSPSequence.greaterThanOrEqual(firstRtmtSeq, recovery.next) else { return [] }
        // The whole burst arrived: send one more packet next time, as after any clean burst.
        congestionWindowPackets = min(congestionWindowPackets + 1, configuration.maxCongestionWindowPackets)
        let burst = buildRetransmitActions(
            from: firstRtmtSeq,
            to: destination,
            maxPackets: min(Self.maxRetransmitBurstPackets, congestionWindowPackets),
            before: recovery.end
        )
        recovery.next = burst.end
        lossRecovery = recovery
        return burst.actions
    }

    /// The timeout to use while there is progress: the backoff of earlier timeouts is over.
    private mutating func resetRetransmitBackoff() {
        if let smoothedRTT, let rttVariance {
            currentRetransmitInterval = min(
                configuration.maxRetransmitInterval,
                max(configuration.minRetransmitInterval, smoothedRTT + rttVariance * 2)
            )
        } else {
            currentRetransmitInterval = configuration.retransmitInterval
        }
    }

    /// A Probe (`0xC0`), which a live peer answers at once (p. 12-14). Empty unless open.
    mutating func probe() -> [ADSPAction] {
        guard state == .open || state == .closing, let dest = remoteAddress else { return [] }
        return [.send(packet: makeControlPacket(.probeOrAck, ackRequest: true), to: dest)]
    }

    /// Handle connection probe timer expiration ("Half-open connections and the connection
    /// timer", p. 12-5; Figs. 12-5 & 12-6 pp. 12-18–12-19).
    ///
    /// With default `maxProbeRetries == 4` and `probeInterval == 30 s`, expirations 1–3
    /// emit `Probe (0xC0)` and the 4th expiration (120 s) sends `CloseAdvice (0x85)` and
    /// tears down the connection with ``ADSPError/connectionTimedOut``.
    public mutating func onProbeTimerExpired() -> [ADSPAction] {
        guard (state == .open || state == .closing), let dest = remoteAddress else { return [] }

        probeMissedCount += 1
        if probeMissedCount < configuration.maxProbeRetries {
            // Expirations 1, 2, 3 (default): send Probe (0xC0) and restart probe timer (p. 12-5, Fig. 12-5).
            return [.send(packet: makeControlPacket(.probeOrAck, ackRequest: true), to: dest)]
        }

        // 4th expiration (120 s): declare half-open, transmit Close Advice (0x85) per Fig. 12-6
        // (p. 12-19), and immediately tear down the connection end.
        return sendCloseAdviceAndClose(error: .connectionTimedOut)
    }

    /// Handle Attention retransmit timer expiration ("Attention messages", p. 12-21).
    public mutating func onAttentionTimerExpired() -> [ADSPAction] {
        guard (state == .open || state == .closing),
              let msg = inFlightAttention,
              let dest = remoteAddress else {
            return []
        }
        let pkt = ADSPPacket.attention(
            sourceConnID: localConnID,
            attnSendSeq: attnSendSeq,
            attnRecvSeq: attnRecvSeq,
            message: msg
        )
        return [.send(packet: pkt, to: dest)]
    }

    /// Handle Forward Reset retransmit timer expiration ("Forward resets", p. 12-10).
    public mutating func onForwardResetTimerExpired() -> [ADSPAction] {
        guard state == .open,
              let resetSeq = pendingForwardResetSeq,
              let dest = remoteAddress else {
            return []
        }
        let pkt = makeControlPacket(.forwardReset, firstByteSeq: resetSeq, ackRequest: false)
        return [.send(packet: pkt, to: dest)]
    }

    // MARK: - Open Handshake Handlers

    /// Process open-phase packets while `.openingActive` (Figs. 12-8, 12-9, 12-10, 12-17, 12-19).
    private mutating func handleIncomingDuringOpeningActive(
        _ packet: ADSPPacket,
        from source: AppleTalkAddress
    ) -> [ADSPAction] {
        guard case .open(let params) = packet.body,
              let code = packet.header.descriptor.controlCode else {
            return []
        }

        switch code {
        case .openDenial:
            // OpenDenial carries Source ConnID = 0 and matches by Destination ConnID (Fig. 12-10 p. 12-27).
            guard params.destinationConnID == localConnID else { return [] }
            transitionToClosed()
            return [.closed(.connectionDenied)]

        case .openRequestAndAck:
            guard params.destinationConnID == localConnID,
                  packet.header.sourceConnID != ADSPConstants.unknownConnID else {
                return []
            }
            guard params.version == ADSPConstants.protocolVersion else {
                let denial = ADSPPacket.openDenial(destinationConnID: packet.header.sourceConnID)
                transitionToClosed()
                return [.send(packet: denial, to: source), .closed(.versionMismatch(params.version))]
            }
            if let filter = addressFilter, source != filter {
                // Requester address filter rejected responder (Fig. 12-19, pp. 12-37–12-38):
                // reply with Open Connection Denial and abort open.
                let denial = ADSPPacket.openDenial(destinationConnID: packet.header.sourceConnID)
                transitionToClosed()
                return [.send(packet: denial, to: source), .closed(.connectionDenied)]
            }

            // Adopt responder's actual DDP source address to support connection-listening
            // server handoff to an alternate socket or node (Fig. 12-17, pp. 12-35–12-36).
            establishRemoteParameters(from: packet.header, openParameters: params, source: source)
            state = .open
            probeMissedCount = 0
            // Complete 3-way handshake with OpenAck (0x82) carrying PktFirstByteSeq = FirstRtmtSeq (p. 12-25).
            let ack = makeOpenPacket(code: .openAck, dstConnID: remoteConnID, firstByteSeq: firstRtmtSeq)
            return [.send(packet: ack, to: source), .opened]

        case .openRequest:
            // Simultaneous open: peer sent OpenReq to us at the same time (Fig. 12-9 p. 12-26).
            // Match on target RemAddr so only one connection forms between the two sockets.
            guard source == remoteAddress,
                  packet.header.sourceConnID != ADSPConstants.unknownConnID else {
                return []
            }
            guard params.version == ADSPConstants.protocolVersion else {
                let denial = ADSPPacket.openDenial(destinationConnID: packet.header.sourceConnID)
                transitionToClosed()
                return [.send(packet: denial, to: source), .closed(.versionMismatch(params.version))]
            }

            establishRemoteParameters(from: packet.header, openParameters: params, source: source)
            state = .openingSimultaneous
            let ack = makeOpenPacket(code: .openAck, dstConnID: remoteConnID, firstByteSeq: firstRtmtSeq)
            return [.send(packet: ack, to: source)]

        default:
            return []
        }
    }

    /// Process open-phase packets while `.openingPassive` (Figs. 12-8, 12-12, 12-19).
    private mutating func handleIncomingDuringOpeningPassive(
        _ packet: ADSPPacket,
        from source: AppleTalkAddress
    ) -> [ADSPAction] {
        guard source == remoteAddress else { return [] }
        guard case .open(let params) = packet.body,
              let code = packet.header.descriptor.controlCode else {
            return []
        }

        switch code {
        case .openDenial:
            guard params.destinationConnID == localConnID else { return [] }
            transitionToClosed()
            return [.closed(.connectionDenied)]

        case .openAck:
            guard packet.header.sourceConnID == remoteConnID,
                  params.destinationConnID == localConnID,
                  params.version == ADSPConstants.protocolVersion else {
                return []
            }
            updateSendWindow(nextRecvSeq: packet.header.nextRecvSeq, recvWindow: packet.header.recvWindow)
            state = .open
            probeMissedCount = 0
            return [.opened]

        case .openRequest:
            // Retransmitted OpenReq arrived while we still await OpenAck (Fig. 12-12 p. 12-30):
            // re-send OpenReqAck (0x83).
            guard packet.header.sourceConnID == remoteConnID else { return [] }
            let reply = makeOpenPacket(code: .openRequestAndAck, dstConnID: remoteConnID, firstByteSeq: sendSeq)
            return [.send(packet: reply, to: source)]

        default:
            return []
        }
    }

    /// Process open-phase packets while `.openingSimultaneous` (Fig. 12-9 p. 12-26, Fig. 12-13 p. 12-31).
    private mutating func handleIncomingDuringOpeningSimultaneous(
        _ packet: ADSPPacket,
        from source: AppleTalkAddress
    ) -> [ADSPAction] {
        guard source == remoteAddress else { return [] }
        guard case .open(let params) = packet.body,
              let code = packet.header.descriptor.controlCode else {
            return []
        }

        switch code {
        case .openDenial:
            guard params.destinationConnID == localConnID else { return [] }
            transitionToClosed()
            return [.closed(.connectionDenied)]

        case .openAck:
            guard packet.header.sourceConnID == remoteConnID,
                  params.destinationConnID == localConnID,
                  params.version == ADSPConstants.protocolVersion else {
                return []
            }
            updateSendWindow(nextRecvSeq: packet.header.nextRecvSeq, recvWindow: packet.header.recvWindow)
            state = .open
            probeMissedCount = 0
            return [.opened]

        case .openRequestAndAck:
            // Peer retried with OpenReqAck per Fig. 12-13 (p. 12-31): transition to .open and
            // re-send OpenAck so the peer also finishes opening.
            guard packet.header.sourceConnID == remoteConnID,
                  params.destinationConnID == localConnID,
                  params.version == ADSPConstants.protocolVersion else {
                return []
            }
            updateSendWindow(nextRecvSeq: packet.header.nextRecvSeq, recvWindow: packet.header.recvWindow)
            state = .open
            probeMissedCount = 0
            let ack = makeOpenPacket(code: .openAck, dstConnID: remoteConnID, firstByteSeq: firstRtmtSeq)
            return [.send(packet: ack, to: source), .opened]

        case .openRequest:
            guard packet.header.sourceConnID == remoteConnID else { return [] }
            let ack = makeOpenPacket(code: .openAck, dstConnID: remoteConnID, firstByteSeq: firstRtmtSeq)
            return [.send(packet: ack, to: source)]

        default:
            return []
        }
    }

    // MARK: - Open/Closing State Packet Handler

    /// Process any packet received while `.open` or `.closing`.
    private mutating func handleIncomingWhileOpen(
        _ packet: ADSPPacket,
        from source: AppleTalkAddress
    ) -> [ADSPAction] {
        // Reject stale packets from prior connections by requiring both RemAddr and RemConnID
        // to match ("Connection identifiers", p. 12-6).
        guard source == remoteAddress, packet.header.sourceConnID == remoteConnID else {
            return []
        }

        // Classic .DSP (DRVR:126, FUN_0000185a) & Open Transport 1.1.2 OTLib$adsp (CD30:30,
        // FUN_10002c4c) both drop inbound Attention (0x50) and AttentionAck (0x90) packets when
        // PktAttnRecvWdw != 0 (Inside AppleTalk Ch. 12 Fig. 12-7 p. 12-20, p. 12-21).
        if packet.header.descriptor.isAttention, packet.header.recvWindow != 0 {
            return []
        }

        // Any valid packet received on this connection resets the 30 s connection probe timer
        // ("Half-open connections and the connection timer", p. 12-5).
        probeMissedCount = 0

        // Attention packets carry attention sequence numbers and PktAttnRecvWdw = 0 in the
        // shared header fields and MUST NOT modify data-stream FirstRtmtSeq or SendWdwSeq
        // ("Attention messages", pp. 12-20–12-21, Fig. 12-7).
        if packet.header.descriptor.isAttention {
            return handleIncomingAttention(packet, from: source)
        }

        // Retransmitted OpenReq / OpenReqAck arriving when already open (Figs. 12-15 & 12-16, pp. 12-32–12-34).
        if case .open = packet.body, let code = packet.header.descriptor.controlCode {
            return handleRetransmittedOpenWhileOpen(code: code, packet: packet, from: source)
        }

        var actions: [ADSPAction] = []

        // 1. Every valid non-attention packet carries implicit ACK (PktNextRecvSeq) and
        //    receive window (PktRecvWdw) updates, processed even if its data payload is later
        //    discarded as out of sequence ("Error recovery and acknowledgments", p. 12-8).
        var (ackAdvanced, windowExpanded) = processAckAndWindow(
            nextRecvSeq: packet.header.nextRecvSeq,
            recvWindow: packet.header.recvWindow
        )
        if ackAdvanced || windowExpanded {
            actions.append(.sendSpaceAvailable)
        }

        var sentImmediateReply = false

        // 2. Dispatch by packet body.
        switch packet.body {
        case .data(let payload):
            let eom = packet.header.descriptor.isEOM
            let (dataActions, sentAdvice) = handleIncomingData(
                firstByteSeq: packet.header.firstByteSeq,
                payload: payload,
                eom: eom,
                from: source
            )
            actions.append(contentsOf: dataActions)
            if sentAdvice { sentImmediateReply = true }

        case .control:
            if let code = packet.header.descriptor.controlCode {
                switch code {
                case .probeOrAck:
                    // Probe (AckRequest=1, 0xC0) is answered in step 4 below (p. 12-14).
                    break

                case .closeAdvice:
                    // Verify Close Connection Advice is properly sequenced ("Connection closing",
                    // p. 12-39): if PktFirstByteSeq == RecvSeq, close immediately; if within
                    // the live receive window ahead of RecvSeq, defer until delayed data arrives;
                    // otherwise discard stale/bogus Close Advice.
                    let closeSeq = packet.header.firstByteSeq
                    if closeSeq == recvSeq {
                        isPeerClosed = true
                        transitionToClosed()
                        actions.append(.closed(nil))
                        return actions
                    } else if ADSPSequence.inClosedRange(closeSeq, from: recvSeq, to: recvSeq &+ UInt32(recvWindow)) {
                        pendingPeerCloseSeq = closeSeq
                    }

                case .forwardReset:
                    // Per "Forward resets" (p. 12-10): accept iff RecvSeq <= PktFirstByteSeq <= RecvSeq + RecvWdw.
                    let resetSeq = packet.header.firstByteSeq
                    let windowUpper = recvSeq &+ UInt32(recvWindow)
                    if ADSPSequence.inClosedRange(resetSeq, from: recvSeq, to: windowUpper) {
                        deliveredQueue.removeAll()
                        deliveredSeqCount = 0
                        outOfOrderBuffer.removeAll()
                        consecutiveOutOfOrderCount = 0
                        pendingPeerCloseSeq = nil
                        recvSeq = resetSeq
                        actions.append(.forwardResetReceived)
                    }
                    // Always reply with Forward Reset Ack (0x87) carrying current RecvSeq —
                    // even when the Forward Reset was disregarded as out of range (p. 12-10).
                    let ack = makeControlPacket(.forwardResetAck, ackRequest: false)
                    actions.append(.send(packet: ack, to: source))
                    sentImmediateReply = true

                case .forwardResetAck:
                    if pendingForwardResetSeq != nil {
                        // Valid iff SendSeq <= PktNextRecvSeq <= SendWdwSeq + 1 ("Forward resets", p. 12-10).
                        if ADSPSequence.inClosedRange(packet.header.nextRecvSeq, from: sendSeq, to: sendWindowEnd) {
                            pendingForwardResetSeq = nil
                            // Apply the peer's newly reclaimed receive window immediately.
                            if updateSendWindow(nextRecvSeq: packet.header.nextRecvSeq, recvWindow: packet.header.recvWindow) {
                                windowExpanded = true
                                actions.append(.sendSpaceAvailable)
                            }
                            actions.append(.forwardResetAcknowledged)
                        }
                    }

                case .retransmitAdvice:
                    // Peer advises immediate retransmission starting at PktNextRecvSeq
                    // ("Control packets", p. 12-15).
                    if pendingForwardResetSeq == nil && hasUnackedSendData {
                        let startSeq = ADSPSequence.inClosedRange(
                            packet.header.nextRecvSeq,
                            from: firstRtmtSeq,
                            to: sendSeq
                        ) ? packet.header.nextRecvSeq : firstRtmtSeq
                        let rtmt = buildRetransmitActions(
                            from: startSeq,
                            to: source,
                            maxPackets: Self.maxRetransmitBurstPackets
                        ).actions
                        if !rtmt.isEmpty {
                            actions.append(contentsOf: rtmt)
                            sentImmediateReply = true
                        }
                    }

                case .openRequest, .openAck, .openRequestAndAck, .openDenial:
                    break
                }
            }

        case .open, .attention, .attentionAck:
            break
        }

        // Complete a deferred peer Close Connection Advice once intervening data fills the gap (p. 12-39).
        if let closeSeq = pendingPeerCloseSeq, recvSeq == closeSeq {
            pendingPeerCloseSeq = nil
            isPeerClosed = true
            if packet.header.descriptor.isAckRequest && !sentImmediateReply {
                actions.append(.send(packet: makeControlPacket(.probeOrAck, ackRequest: false), to: source))
            }
            transitionToClosed()
            actions.append(.closed(nil))
            return actions
        }

        // Complete a graceful local close once all queued send data has been acknowledged (p. 12-38).
        if state == .closing && isSendQueueEmpty {
            actions.append(contentsOf: sendCloseAdviceAndClose(error: nil))
            return actions
        }

        // Send the next part of what a timeout found lost, before any new data.
        if ackAdvanced {
            let retransmission = continueLossRecovery(to: source)
            if !retransmission.isEmpty {
                actions.append(contentsOf: retransmission)
                sentImmediateReply = true
            }
        }

        // 3. Flush newly unblocked outbound data (also piggybacks our updated RecvSeq / RecvWdw).
        if ackAdvanced || windowExpanded || (pendingForwardResetSeq == nil && hasUnsentSendData) {
            let flushActions = flushUnsentData()
            if !flushActions.isEmpty {
                actions.append(contentsOf: flushActions)
                sentImmediateReply = true
            }
        }

        // 4. Honor AckRequest (0x40) immediately with current RecvSeq & RecvWdw, even if the
        //    incoming packet's data was discarded as out of sequence ("Packet format", p. 12-12).
        if packet.header.descriptor.isAckRequest && !sentImmediateReply {
            actions.append(.send(packet: makeControlPacket(.probeOrAck, ackRequest: false), to: source))
        }

        return actions
    }

    /// Handle a retransmitted `OpenReq` or `OpenReqAck` arriving while already `.open`
    /// ("Error recovery in the connection-opening dialog", pp. 12-32–12-34, Figs. 12-15 & 12-16).
    private mutating func handleRetransmittedOpenWhileOpen(
        code: ADSPControlCode,
        packet: ADSPPacket,
        from source: AppleTalkAddress
    ) -> [ADSPAction] {
        guard code == .openRequest || code == .openRequestAndAck else { return [] }
        // Compare PktFirstByteSeq against our RecvSeq:
        // - Equal (Fig. 12-15, p. 12-33): we have not yet received data from the peer, so the
        //   peer likely missed our OpenAck — re-send OpenAck with PktFirstByteSeq = FirstRtmtSeq
        //   and retransmit any unacked data.
        // - Not equal (Fig. 12-16, p. 12-34): data has already flowed from peer, so this is a
        //   late duplicate — discard.
        guard packet.header.firstByteSeq == recvSeq else {
            return []
        }

        var actions: [ADSPAction] = []
        let openAck = makeOpenPacket(code: .openAck, dstConnID: remoteConnID, firstByteSeq: firstRtmtSeq)
        actions.append(.send(packet: openAck, to: source))

        if hasUnackedSendData && pendingForwardResetSeq == nil {
            actions.append(contentsOf: buildRetransmitActions(
                from: firstRtmtSeq,
                to: source,
                maxPackets: Self.maxRetransmitBurstPackets
            ).actions)
        }
        return actions
    }

    /// Process an inbound Attention Data (`0x50`) or Attention Ack (`0x90`) packet
    /// ("Attention messages", pp. 12-19–12-22, Fig. 12-7 p. 12-20).
    private mutating func handleIncomingAttention(
        _ packet: ADSPPacket,
        from source: AppleTalkAddress
    ) -> [ADSPAction] {
        var actions: [ADSPAction] = []

        // Both Attention Data (0x50) and Attention Ack (0x90) carry PktAttnRecvSeq and can
        // acknowledge our outstanding Attention message when PktAttnRecvSeq == AttnSendSeq + 1
        // (mod 2^32) ("Attention messages", pp. 12-21–12-22).
        if inFlightAttention != nil && packet.header.nextRecvSeq == (attnSendSeq &+ 1) {
            attnSendSeq &+= 1
            inFlightAttention = nil
            actions.append(.attentionAcknowledged)
        }

        if case .attention(let msg) = packet.body {
            // Per "Attention messages" (p. 12-21): accept and increment AttnRecvSeq ONLY
            // when PktAttnSendSeq == AttnRecvSeq AND local attention buffer space is available.
            // When full, discard without advancing AttnRecvSeq so the peer retransmits until
            // the application drains a buffered attention message.
            if packet.header.firstByteSeq == attnRecvSeq,
               attentionReceiveQueue.count < configuration.maxBufferedAttentions {
                attentionReceiveQueue.append(msg)
                attnRecvSeq &+= 1
                actions.append(.attentionReceived(msg))
            }
            // Always reply with Attention Ack (0x90) carrying current AttnRecvSeq because
            // AckRequest is set on 0x50 (p. 12-12): acknowledges acceptance when AttnRecvSeq
            // advanced, or reports unchanged AttnRecvSeq on duplicate / full buffer.
            let ack = ADSPPacket.attentionAck(
                sourceConnID: localConnID,
                attnSendSeq: attnSendSeq,
                attnRecvSeq: attnRecvSeq
            )
            actions.append(.send(packet: ack, to: source))
        }

        return actions
    }

    // MARK: - Data Stream Receive & Out-of-Order Reassembly

    /// Accept, trim, buffer, or discard an incoming Data packet per Chapter 12
    /// ("Sequence numbers", p. 12-7; "Flow control and windows", p. 12-9; "Control packets", p. 12-15).
    private mutating func handleIncomingData(
        firstByteSeq pktSeq: UInt32,
        payload: Data,
        eom: Bool,
        from source: AppleTalkAddress
    ) -> (actions: [ADSPAction], sentRetransmitAdvice: Bool) {
        // Sequence footprint includes 1 virtual byte for EOM when present ("ADSP messages", p. 12-9).
        let pktLen = UInt32(payload.count) &+ (eom ? 1 : 0)
        guard pktLen > 0 else {
            return ([], false)
        }

        let pktEnd = pktSeq &+ pktLen
        let windowEnd = recvSeq &+ UInt32(recvWindow)

        // Entirely before RecvSeq (duplicate already delivered) -> discard (p. 12-7).
        if ADSPSequence.lessThanOrEqual(pktEnd, recvSeq) {
            return ([], false)
        }
        // Entirely at or beyond advertised receive window -> discard (p. 12-9).
        if ADSPSequence.greaterThanOrEqual(pktSeq, windowEnd) {
            return ([], false)
        }
        // Overflows available receive buffer space -> discard ("Flow control and windows", p. 12-9).
        if ADSPSequence.greaterThan(pktEnd, windowEnd) {
            return ([], false)
        }

        // Trim any prefix overlapping already-received sequence numbers (optional in-window
        // overlap trimming per "Sequence numbers", p. 12-7).
        var effectiveSeq = pktSeq
        var effectiveData = payload
        if ADSPSequence.lessThan(pktSeq, recvSeq) {
            let trim = Int(recvSeq &- pktSeq)
            if trim >= effectiveData.count {
                effectiveData = Data()
            } else {
                effectiveData = Data(effectiveData[(effectiveData.startIndex + trim)..<effectiveData.endIndex])
            }
            effectiveSeq = recvSeq
        }

        if effectiveSeq == recvSeq {
            consecutiveOutOfOrderCount = 0
            appendDelivered(data: effectiveData, eom: eom)
            recvSeq = pktEnd
            drainOutOfOrderBuffer()
            return ([.dataAvailable], false)
        }

        // In-window out-of-order segment: buffer for reassembly (p. 12-7) and emit
        // Retransmit Advice (0x88) once consecutive out-of-order threshold is reached (p. 12-15).
        insertOutOfOrder(OutOfOrderSegment(seq: effectiveSeq, data: effectiveData, eom: eom))
        consecutiveOutOfOrderCount += 1

        if consecutiveOutOfOrderCount >= configuration.retransmitAdviceThreshold {
            consecutiveOutOfOrderCount = 0
            let advice = makeControlPacket(.retransmitAdvice, ackRequest: false)
            return ([.send(packet: advice, to: source)], true)
        }

        return ([], false)
    }

    private mutating func appendDelivered(data: Data, eom: Bool) {
        let seg = ReceivedSegment(data: data, eom: eom)
        guard seg.seqLength > 0 else { return }
        deliveredQueue.append(seg)
        deliveredSeqCount += seg.seqLength
    }

    /// Insert an out-of-order segment sorted by modular offset `(seq &- recvSeq)`.
    /// Because every buffered segment lies inside `[recvSeq, recvSeq + recvWindow)`
    /// (`recvWindow <= 65535`), unsigned offset ordering is completely immune to 32-bit wraparound.
    private mutating func insertOutOfOrder(_ segment: OutOfOrderSegment) {
        if outOfOrderBuffer.contains(where: { $0.seq == segment.seq && $0.seqLength >= segment.seqLength }) {
            return
        }
        if outOfOrderBuffer.count >= Self.maxOutOfOrderSegments {
            if let last = outOfOrderBuffer.last,
               (segment.seq &- recvSeq) >= (last.seq &- recvSeq) {
                return
            }
            outOfOrderBuffer.removeLast()
        }

        let offset = segment.seq &- recvSeq
        let insertIdx = outOfOrderBuffer.firstIndex(where: { ($0.seq &- recvSeq) > offset }) ?? outOfOrderBuffer.endIndex
        outOfOrderBuffer.insert(segment, at: insertIdx)
    }

    /// Merge any buffered out-of-order segments that are now contiguous with or overlapping
    /// `recvSeq` into `deliveredQueue`.
    private mutating func drainOutOfOrderBuffer() {
        while let first = outOfOrderBuffer.first {
            if ADSPSequence.greaterThan(first.seq, recvSeq) {
                break
            }
            outOfOrderBuffer.removeFirst()

            let segEnd = first.endSeq
            if ADSPSequence.lessThanOrEqual(segEnd, recvSeq) {
                continue
            }

            // Trim any overlapping prefix if `first.seq < recvSeq`.
            let trim = Int(recvSeq &- first.seq)
            let trimmedData: Data
            if trim == 0 {
                trimmedData = first.data
            } else if trim >= first.data.count {
                trimmedData = Data()
            } else {
                trimmedData = Data(first.data[(first.data.startIndex + trim)..<first.data.endIndex])
            }
            appendDelivered(data: trimmedData, eom: first.eom)
            recvSeq = segEnd
        }
    }

    // MARK: - ACK, Window & Send Packetization

    /// Validate `PktNextRecvSeq` and apply acknowledgment + non-shrinking send-window updates
    /// ("Error recovery and acknowledgments", p. 12-8; "Flow control and windows", p. 12-9)
    /// and adaptive congestion window growth (`OTLib$adsp` `CD30:30` `FUN_10002b8c`, `.DSP` `FUN_000019a4`).
    private mutating func processAckAndWindow(
        nextRecvSeq: UInt32,
        recvWindow: UInt16
    ) -> (ackAdvanced: Bool, windowExpanded: Bool) {
        // Ignore out-of-range PktNextRecvSeq (and its derived SendWdwSeq) unless
        // FirstRtmtSeq <= PktNextRecvSeq <= SendSeq (p. 12-8).
        guard ADSPSequence.inClosedRange(nextRecvSeq, from: firstRtmtSeq, to: sendSeq) else {
            return (false, false)
        }
        var ackAdvanced = false
        if nextRecvSeq != firstRtmtSeq {
            let prevInFlightCount = inFlightPacketEndSeqs.count
            trimSendQueue(through: nextRecvSeq)
            firstRtmtSeq = nextRecvSeq
            if lossRecovery != nil { resetRetransmitBackoff() }
            inFlightPacketEndSeqs.removeAll { ADSPSequence.lessThanOrEqual($0, nextRecvSeq) }
            // OTLib$adsp FUN_10002b8c (lines 1550-1555): when a full cwnd burst is cleanly
            // acknowledged without retransmissions, grow cwnd by +1 up to maxCongestionWindowPackets (50).
            if !hadRetransmitInCurrentFlight,
               prevInFlightCount >= congestionWindowPackets,
               inFlightPacketEndSeqs.count < prevInFlightCount,
               congestionWindowPackets < configuration.maxCongestionWindowPackets {
                congestionWindowPackets += 1
            }
            if inFlightPacketEndSeqs.isEmpty {
                hadRetransmitInCurrentFlight = false
            }
            ackAdvanced = true
        }
        let windowExpanded = updateSendWindow(nextRecvSeq: nextRecvSeq, recvWindow: recvWindow)
        return (ackAdvanced, windowExpanded)
    }

    /// Advance `sendWindowEnd` (`SendWdwSeq + 1`) monotonically.
    ///
    /// Per "Flow control and windows" (p. 12-9), ADSP never revokes previously advertised
    /// buffer space: updates that would shrink `SendWdwSeq` (e.g., from reordered packets)
    /// are ignored.
    @discardableResult
    private mutating func updateSendWindow(nextRecvSeq: UInt32, recvWindow: UInt16) -> Bool {
        let candidateEnd = nextRecvSeq &+ UInt32(recvWindow)
        if ADSPSequence.greaterThan(candidateEnd, sendWindowEnd) {
            sendWindowEnd = candidateEnd
            return true
        }
        return false
    }

    /// Remove acknowledged sequence units strictly preceding `ackSeq` from `sendQueue`.
    private mutating func trimSendQueue(through ackSeq: UInt32) {
        while let first = sendQueue.first {
            let end = first.endSeq
            if ADSPSequence.lessThanOrEqual(end, ackSeq) {
                sendQueue.removeFirst()
                continue
            }
            if ADSPSequence.lessThan(first.seq, ackSeq) {
                let trim = Int(ackSeq &- first.seq)
                var updated = first
                if trim >= updated.data.count {
                    updated.data = Data()
                } else {
                    updated.data = Data(updated.data[(updated.data.startIndex + trim)..<updated.data.endIndex])
                }
                updated.seq = ackSeq
                sendQueue[0] = updated
            }
            break
        }
    }

    /// Segment and emit queued unsent bytes `[SendSeq, nextEnqueueSeq)` up to `sendWindowEnd`
    /// and bounded by `congestionWindowPackets` (`.DSP` `FUN_000019a4`, `OTLib$adsp` `FUN_10002b8c`).
    private mutating func flushUnsentData() -> [ADSPAction] {
        guard (state == .open || state == .closing),
              pendingForwardResetSeq == nil,
              let dest = remoteAddress else {
            return []
        }

        var actions: [ADSPAction] = []
        var cursor = sendSeq

        while cursor != nextEnqueueSeq {
            // Respect adaptive congestion window (max unacknowledged packets in flight).
            guard inFlightPacketEndSeqs.count < congestionWindowPackets else { break }

            let avail = ADSPSequence.distance(from: cursor, to: sendWindowEnd)
            guard avail > 0 else { break }

            guard let built = extractPacket(startingAt: cursor, maxSeqUnits: Int(avail)) else {
                break
            }

            let nextCursor = cursor &+ built.consumedSeqUnits
            inFlightPacketEndSeqs.append(nextCursor)

            // Set AckRequest (0x40) when reaching the end of the remote window, hitting the
            // congestion window limit, finishing the current send burst, or carrying EOM
            // (Inside AppleTalk Fig. 12-3 p. 12-16; OTLib$adsp FUN_100013b8 EOM|AckReq = 0x60).
            let hitsWindowLimit = nextCursor == sendWindowEnd
            let hitsCongestionLimit = inFlightPacketEndSeqs.count >= congestionWindowPackets
            let finishesBurst = nextCursor == nextEnqueueSeq
            let requestAck = hitsWindowLimit || hitsCongestionLimit || finishesBurst || built.eom

            let pkt = makeDataPacket(
                firstByteSeq: cursor,
                payload: built.payload,
                ackRequest: requestAck,
                eom: built.eom
            )
            actions.append(.send(packet: pkt, to: dest))
            cursor = nextCursor
            sendSeq = cursor
        }

        return actions
    }

    /// Build up to `maxPackets` retransmission packets starting at `startSeq` up to `SendSeq`, or
    /// `limitSeq` if given. `end` is where the next one would start
    /// ("Error recovery and acknowledgments", p. 12-8; Fig. 12-4 p. 12-17).
    private mutating func buildRetransmitActions(
        from startSeq: UInt32,
        to destination: AppleTalkAddress,
        maxPackets: Int,
        before limitSeq: UInt32? = nil
    ) -> (actions: [ADSPAction], end: UInt32) {
        // Bound retransmission by min(sendWindowEnd, sendSeq) and allow coalescing small
        // segments into up to 572-byte packets per "Error recovery and acknowledgments" (p. 12-8).
        let lastSeq = limitSeq ?? sendSeq
        let upperBound = ADSPSequence.lessThan(sendWindowEnd, lastSeq) ? sendWindowEnd : lastSeq
        var cursor = startSeq
        var packets: [(seq: UInt32, payload: Data, eom: Bool)] = []

        while packets.count < maxPackets && ADSPSequence.lessThan(cursor, upperBound) {
            let limit = Int(ADSPSequence.distance(from: cursor, to: upperBound))
            guard limit > 0, let built = extractPacket(startingAt: cursor, maxSeqUnits: limit) else {
                break
            }
            packets.append((cursor, built.payload, built.eom))
            cursor &+= built.consumedSeqUnits
        }

        var actions: [ADSPAction] = []
        for (idx, item) in packets.enumerated() {
            // Request an immediate ACK on the final packet of the retransmit burst.
            let isLast = idx == packets.count - 1
            let pkt = makeDataPacket(
                firstByteSeq: item.seq,
                payload: item.payload,
                ackRequest: isLast,
                eom: item.eom
            )
            actions.append(.send(packet: pkt, to: destination))
        }
        return (actions, cursor)
    }

    /// Build one ADSP Data packet starting at `cursor`, coalescing adjacent send-queue
    /// segments up to `min(572, maxSeqUnits)` bytes while honoring EOM boundaries
    /// ("ADSP messages", p. 12-9; "Packet format", p. 12-12).
    private func extractPacket(
        startingAt cursor: UInt32,
        maxSeqUnits: Int
    ) -> (payload: Data, eom: Bool, consumedSeqUnits: UInt32)? {
        guard maxSeqUnits > 0 else { return nil }

        var payload = Data()
        var eom = false
        var pos = cursor
        var remainingBudget = maxSeqUnits

        for seg in sendQueue {
            let segEnd = seg.endSeq
            if ADSPSequence.lessThanOrEqual(segEnd, pos) {
                continue
            }
            if ADSPSequence.greaterThan(seg.seq, pos) {
                break
            }

            let offsetInSeg = Int(pos &- seg.seq)
            let dataBytesLeft = max(0, seg.data.count - offsetInSeg)

            if dataBytesLeft > 0 {
                let maxPacketBytesLeft = ADSPConstants.maxDataPayloadSize - payload.count
                let take = min(dataBytesLeft, min(maxPacketBytesLeft, remainingBudget))
                if take > 0 {
                    let startIdx = seg.data.startIndex + offsetInSeg
                    payload.append(seg.data[startIdx..<(startIdx + take)])
                    pos &+= UInt32(take)
                    remainingBudget -= take
                }

                // Packet hit either 572-byte limit or remote receive window limit.
                if take < dataBytesLeft {
                    break
                }
            }

            // Reached the end of `seg`'s bytes: attach EOM iff 1 sequence unit remains in
            // the window budget (p. 12-9). If budget is 0, leave the EOM at `pos` to be sent
            // as a zero-byte EOM-only packet once the window opens by at least 1.
            if seg.eom {
                if remainingBudget >= 1 {
                    eom = true
                    pos &+= 1
                    remainingBudget -= 1
                }
                // Never coalesce bytes from a subsequent message across an EOM boundary.
                break
            }

            if payload.count >= ADSPConstants.maxDataPayloadSize || remainingBudget == 0 {
                break
            }
        }

        let consumed = pos &- cursor
        guard consumed > 0 else { return nil }
        return (payload, eom, consumed)
    }

    // MARK: - Helpers

    /// Populate remote connection parameters from a peer's `OpenReq` or `OpenReqAck`
    /// ("Connection opening", p. 12-23).
    private mutating func establishRemoteParameters(
        from header: ADSPHeader,
        openParameters params: ADSPOpenParameters,
        source: AppleTalkAddress
    ) {
        // Per p. 12-23:
        // RemAddr = DDP source address, RemConnID = Source ConnID,
        // SendSeq = FirstRtmtSeq = PktNextRecvSeq,
        // SendWdwSeq = PktNextRecvSeq + PktRecvWdw - 1 (stored as exclusive sendWindowEnd),
        // AttnSendSeq = PktAttnRecvSeq.
        self.remoteAddress = source
        self.remoteConnID = header.sourceConnID
        self.sendSeq = header.nextRecvSeq
        self.firstRtmtSeq = header.nextRecvSeq
        self.nextEnqueueSeq = header.nextRecvSeq
        self.sendWindowEnd = header.nextRecvSeq &+ UInt32(header.recvWindow)
        self.attnSendSeq = params.attnRecvSeq
    }

    private mutating func makeOpenPacket(
        code: ADSPControlCode,
        dstConnID: UInt16,
        firstByteSeq: UInt32
    ) -> ADSPPacket {
        let wdw = recvWindow
        lastAdvertisedWindowEnd = recvSeq &+ UInt32(wdw)
        return ADSPPacket.open(
            code: code,
            sourceConnID: localConnID,
            firstByteSeq: firstByteSeq,
            nextRecvSeq: recvSeq,
            recvWindow: wdw,
            parameters: ADSPOpenParameters(
                version: ADSPConstants.protocolVersion,
                destinationConnID: dstConnID,
                attnRecvSeq: attnRecvSeq
            )
        )
    }

    private mutating func makeControlPacket(
        _ code: ADSPControlCode,
        firstByteSeq: UInt32? = nil,
        ackRequest: Bool
    ) -> ADSPPacket {
        let wdw = recvWindow
        lastAdvertisedWindowEnd = recvSeq &+ UInt32(wdw)
        return ADSPPacket.control(
            code,
            sourceConnID: localConnID,
            firstByteSeq: firstByteSeq ?? sendSeq,
            nextRecvSeq: recvSeq,
            recvWindow: wdw,
            ackRequest: ackRequest
        )
    }

    private mutating func makeDataPacket(
        firstByteSeq: UInt32,
        payload: Data,
        ackRequest: Bool,
        eom: Bool
    ) -> ADSPPacket {
        let wdw = recvWindow
        lastAdvertisedWindowEnd = recvSeq &+ UInt32(wdw)
        return ADSPPacket.data(
            sourceConnID: localConnID,
            firstByteSeq: firstByteSeq,
            nextRecvSeq: recvSeq,
            recvWindow: wdw,
            payload: payload,
            ackRequest: ackRequest,
            eom: eom
        )
    }

    private mutating func sendCloseAdviceAndClose(error: ADSPError?) -> [ADSPAction] {
        var actions: [ADSPAction] = []
        if let dest = remoteAddress {
            // Close Connection Advice (0x85) carries PktFirstByteSeq = SendSeq so the peer
            // can verify proper sequencing before closing ("Connection closing", p. 12-39).
            let pkt = makeControlPacket(.closeAdvice, firstByteSeq: sendSeq, ackRequest: false)
            actions.append(.send(packet: pkt, to: dest))
        }
        transitionToClosed()
        actions.append(.closed(error))
        return actions
    }

    private mutating func transitionToClosed() {
        state = .closed
        inFlightAttention = nil
        pendingForwardResetSeq = nil
        pendingPeerCloseSeq = nil
        outOfOrderBuffer.removeAll()
        sendQueue.removeAll()
        inFlightPacketEndSeqs.removeAll()
        hadRetransmitInCurrentFlight = false
        lossRecovery = nil
        firstRtmtSeq = sendSeq
        nextEnqueueSeq = sendSeq
        // Preserve `deliveredQueue` so the local application can finish reading already-received
        // in-order bytes before observing EOF.
    }
}
