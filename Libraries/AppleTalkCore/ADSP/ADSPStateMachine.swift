// ADSPStateMachine.swift
// AppleTalkCore
//
// Pure, deterministic state machine for an ADSP connection end implementing
// Inside AppleTalk, Second Edition, Chapter 12:
// - 3-way open handshake, simultaneous open, duplicate open handling, open denial
// - Reliable ordered byte stream with EOM consuming 1 sequence number
// - 32-bit modular sequence wraparound & non-shrinking sliding windows
// - Out-of-order reassembly, overlap trimming, and Retransmit Advice (0x88)
// - Out-of-band stop-and-wait Attention messages (0x50 / 0x90)
// - Forward Reset (0x86) & Forward Reset Ack (0x87)
// - Probe / keepalive timer (0xC0) & sequenced Close Connection Advice (0x85)

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Lifecycle state of an ADSP connection end.
public enum ADSPConnectionState: Equatable, Sendable, CustomStringConvertible {
    case closed
    case openingActive
    case openingPassive
    case openingSimultaneous
    case open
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

/// Chunk returned from the ADSP receive stream.
public struct ADSPReceivedData: Equatable, Sendable {
    public let data: Data
    /// `true` if this chunk terminates an ADSP client message (EOM marker).
    public let eom: Bool

    public init(data: Data, eom: Bool) {
        self.data = data
        self.eom = eom
    }
}

/// Side effects emitted by `ADSPStateMachine` transitions for the transport actor to execute.
public enum ADSPAction: Equatable, Sendable {
    /// Transmit an ADSP packet to `destination`.
    case send(packet: ADSPPacket, to: AppleTalkAddress)
    /// Connection handshake completed and connection is now `.open`.
    case opened
    /// New in-order data (or EOM) is available in the receive queue.
    case dataAvailable
    /// Send buffer space freed (or all queued data acknowledged).
    case sendSpaceAvailable
    /// An in-order out-of-band attention message was accepted from the remote peer.
    case attentionReceived(ADSPAttentionMessage)
    /// Our outstanding attention message was acknowledged by the remote peer.
    case attentionAcknowledged
    /// A valid Forward Reset was received from the remote peer (unread receive data discarded).
    case forwardResetReceived
    /// Our Forward Reset was acknowledged by the remote peer.
    case forwardResetAcknowledged
    /// Connection transitioned to `.closed` (`error == nil` for clean close / peer CloseAdvice).
    case closed(ADSPError?)
}

/// Pure, value-type ADSP connection state machine.
public struct ADSPStateMachine: Sendable {
    // MARK: Nested Buffer Types

    private struct SendSegment: Sendable {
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

    private struct ReceivedSegment: Sendable {
        var data: Data
        var eom: Bool

        var seqLength: Int {
            data.count + (eom ? 1 : 0)
        }
    }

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

    public let localConnID: UInt16
    public let configuration: ADSPConfiguration

    public private(set) var state: ADSPConnectionState = .closed
    public private(set) var remoteAddress: AppleTalkAddress?
    public private(set) var remoteConnID: UInt16 = ADSPConstants.unknownConnID
    public private(set) var addressFilter: AppleTalkAddress?

    // MARK: Data-Stream Sequencing (Ch. 12 pp. 12-10 – 12-11)

    /// Sequence number of the next never-yet-transmitted byte/EOM.
    public private(set) var sendSeq: UInt32
    /// Sequence number of the oldest unacknowledged byte/EOM in the send queue.
    public private(set) var firstRtmtSeq: UInt32
    /// Sequence number of the next byte/EOM to be appended to the send queue.
    public private(set) var nextEnqueueSeq: UInt32
    /// Exclusive upper bound of the remote peer's receive window (`SendWdwSeq + 1`).
    public private(set) var sendWindowEnd: UInt32

    /// Sequence number of the next expected in-order byte/EOM from the remote peer.
    public private(set) var recvSeq: UInt32

    /// Current free receive buffer space advertised in `PktRecvWdw`.
    public var recvWindow: UInt16 {
        let free = Int(configuration.receiveBufferSize) - deliveredSeqCount
        return UInt16(max(0, min(Int(UInt16.max), free)))
    }

    /// Last receive-window right edge (`recvSeq + recvWindow`) advertised to peer.
    private var lastAdvertisedWindowEnd: UInt32

    // MARK: Attention Sequencing (Ch. 12 pp. 12-19 – 12-22)

    public private(set) var attnSendSeq: UInt32
    public private(set) var attnRecvSeq: UInt32
    public private(set) var inFlightAttention: ADSPAttentionMessage?

    // MARK: Forward Reset & Close Tracking

    public private(set) var pendingForwardResetSeq: UInt32?
    /// `true` once a sequenced Close Connection Advice has been accepted from peer.
    public private(set) var isPeerClosed: Bool = false
    /// Deferred Close Advice sequence number when Close Advice arrives ahead of in-flight data.
    private var pendingPeerCloseSeq: UInt32?

    // MARK: Timers & Counters

    public private(set) var openRetriesRemaining: Int = 0
    public private(set) var probeMissedCount: Int = 0
    private var consecutiveOutOfOrderCount: Int = 0

    // MARK: Queues

    private var sendQueue: [SendSegment] = []
    private var deliveredQueue: [ReceivedSegment] = []
    private var deliveredSeqCount: Int = 0
    private var outOfOrderBuffer: [OutOfOrderSegment] = []

    /// Maximum out-of-order segments held simultaneously to bound memory.
    private static let maxOutOfOrderSegments = 128
    /// Maximum packets emitted in a single retransmission tick to avoid burst flooding.
    private static let maxRetransmitBurstPackets = 8

    // MARK: Computed Inspection Properties

    /// Total sequence units currently buffered in the send queue (unacked + unsent).
    public var queuedSendCount: Int {
        Int(nextEnqueueSeq &- firstRtmtSeq)
    }

    /// `true` if there is unacknowledged sent data waiting for ACK.
    public var hasUnackedSendData: Bool {
        firstRtmtSeq != sendSeq
    }

    /// `true` if there is unsent data blocked on the remote receive window (or Forward Reset).
    public var hasUnsentSendData: Bool {
        sendSeq != nextEnqueueSeq
    }

    /// `true` if all enqueued send data has been transmitted and acknowledged.
    public var isSendQueueEmpty: Bool {
        firstRtmtSeq == nextEnqueueSeq
    }

    /// `true` if unread data or an EOM marker is ready for `consumeReceived(maxBytes:)`.
    public var hasReadableData: Bool {
        !deliveredQueue.isEmpty
    }

    /// `true` if the retransmit timer should currently be active.
    public var needsRetransmitTimer: Bool {
        (state == .open || state == .closing)
            && pendingForwardResetSeq == nil
            && (hasUnackedSendData || hasUnsentSendData)
    }

    /// `true` if the open-retry timer should currently be active.
    public var needsOpenTimer: Bool {
        switch state {
        case .openingActive, .openingPassive, .openingSimultaneous:
            return true
        case .closed, .open, .closing:
            return false
        }
    }

    /// `true` if the probe keepalive timer should currently be active.
    public var needsProbeTimer: Bool {
        state == .open || state == .closing
    }

    /// `true` if the attention retransmit timer should currently be active.
    public var needsAttentionTimer: Bool {
        (state == .open || state == .closing) && inFlightAttention != nil
    }

    /// `true` if the forward-reset retransmit timer should currently be active.
    public var needsForwardResetTimer: Bool {
        state == .open && pendingForwardResetSeq != nil
    }

    // MARK: Initialization

    public init(
        localConnID: UInt16,
        configuration: ADSPConfiguration = .standard,
        initialSendSeq: UInt32 = 0,
        initialRecvSeq: UInt32 = 0,
        initialAttnSendSeq: UInt32 = 0,
        initialAttnRecvSeq: UInt32 = 0
    ) {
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
    }

    // MARK: - Open Handshake API

    /// Start an active open handshake by sending `OpenReq (0x81)` to `destination`.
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

        let pkt = makeOpenPacket(code: .openRequest, dstConnID: ADSPConstants.unknownConnID, firstByteSeq: sendSeq)
        return [.send(packet: pkt, to: destination)]
    }

    /// Accept an incoming `OpenReq (0x81)` on a passive listening end, sending
    /// `OpenReqAck (0x83)` (or `OpenDenial (0x84)` on version mismatch).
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

    /// Open a connection end directly (out-of-band parameter exchange per Ch. 12 pp. 12-34 – 12-35).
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

    /// Enqueue client bytes (and optional EOM) for reliable ordered transmission,
    /// returning any packets that can be transmitted immediately within the remote window.
    public mutating func enqueueSend(_ data: Data, eom: Bool = false) -> [ADSPAction] {
        guard state == .open else { return [] }
        guard !data.isEmpty || eom else { return [] }

        sendQueue.append(SendSegment(seq: nextEnqueueSeq, data: data, eom: eom))
        nextEnqueueSeq &+= UInt32(data.count) &+ (eom ? 1 : 0)

        return flushUnsentData()
    }

    /// Consume up to `maxBytes` of contiguous in-order received data, stopping at an
    /// EOM boundary. Returns `nil` when no data or EOM is currently queued.
    ///
    /// Also returns any unsolicited ACK actions needed to advertise newly freed receive window.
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
                // Standalone EOM marker (e.g., 0-byte EOM packet): consumes 0 bytes
                // and closes the current message cleanly even if maxBytes is already full.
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
                // Split this chunk; EOM (if any) remains attached to the unread suffix.
                let splitIdx = first.data.startIndex + remaining
                collected.append(first.data[first.data.startIndex..<splitIdx])
                first.data = Data(first.data[splitIdx..<first.data.endIndex])
                deliveredQueue[0] = first
                deliveredSeqCount -= remaining
                break
            }
        }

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

    /// Initiate sending an out-of-band Attention message (`0x50`).
    ///
    /// Requires `inFlightAttention == nil` (stop-and-wait per Ch. 12 p. 12-20).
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
        let pkt = ADSPPacket.attention(
            sourceConnID: localConnID,
            attnSendSeq: attnSendSeq,
            attnRecvSeq: attnRecvSeq,
            message: message
        )
        return [.send(packet: pkt, to: dest)]
    }

    // MARK: - Forward Reset API

    /// Initiate a Forward Reset (`0x86`), discarding all unsent and unacknowledged
    /// outbound data per Inside AppleTalk Ch. 12 pp. 12-9 – 12-10.
    public mutating func initiateForwardReset() -> [ADSPAction] {
        guard state == .open, let dest = remoteAddress else { return [] }

        // Discard unsent and unacknowledged data; advance FirstRtmtSeq to SendSeq.
        sendQueue.removeAll()
        firstRtmtSeq = sendSeq
        nextEnqueueSeq = sendSeq
        pendingForwardResetSeq = sendSeq

        let pkt = makeControlPacket(.forwardReset, firstByteSeq: sendSeq, ackRequest: false)
        return [.send(packet: pkt, to: dest), .sendSpaceAvailable]
    }

    // MARK: - Close API

    /// Initiate a local close.
    ///
    /// - If `abort == false` and unacknowledged send data remains, enters `.closing`
    ///   until all queued data is acknowledged (or `forceClose()` is called).
    /// - Otherwise immediately transmits `CloseAdvice (0x85)` (if open/closing) and
    ///   transitions to `.closed`.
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

    /// Force immediate teardown (e.g., when `closeDrainTimeout` expires during `.closing`).
    public mutating func forceClose(error: ADSPError? = nil) -> [ADSPAction] {
        guard state != .closed else { return [] }
        if state == .open || state == .closing {
            return sendCloseAdviceAndClose(error: error)
        }
        transitionToClosed()
        return [.closed(error)]
    }

    // MARK: - Incoming Packet Handling

    /// Process a decoded incoming ADSP packet from `source`.
    public mutating func receive(packet: ADSPPacket, from source: AppleTalkAddress) -> [ADSPAction] {
        guard state != .closed else { return [] }

        // Handle open-phase states first (remoteConnID / remoteAddress may still be establishing).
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

    /// Called when the open-handshake retry timer expires.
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
            // Inside AppleTalk Fig. 12-13: simultaneous open retries with OpenReqAck.
            let pkt = makeOpenPacket(code: .openRequestAndAck, dstConnID: remoteConnID, firstByteSeq: sendSeq)
            return [.send(packet: pkt, to: dest)]
        default:
            return []
        }
    }

    /// Called when the data retransmit / zero-window probe timer expires.
    public mutating func onRetransmitTimerExpired() -> [ADSPAction] {
        guard (state == .open || state == .closing), pendingForwardResetSeq == nil, let dest = remoteAddress else {
            return []
        }

        if hasUnackedSendData {
            return buildRetransmitActions(from: firstRtmtSeq, to: dest, maxPackets: Self.maxRetransmitBurstPackets)
        }
        if hasUnsentSendData {
            // Unsent data is blocked on a zero remote receive window: send Probe (0xC0)
            // to solicit an updated PktRecvWdw.
            return [.send(packet: makeControlPacket(.probeOrAck, ackRequest: true), to: dest)]
        }
        return []
    }

    /// Called when the connection probe timer expires (Inside AppleTalk p. 12-5, Figs. 12-5 & 12-6).
    public mutating func onProbeTimerExpired() -> [ADSPAction] {
        guard (state == .open || state == .closing), let dest = remoteAddress else { return [] }

        probeMissedCount += 1
        if probeMissedCount < configuration.maxProbeRetries {
            // Expirations 1, 2, 3 (with default maxProbeRetries == 4): send Probe (0xC0).
            return [.send(packet: makeControlPacket(.probeOrAck, ackRequest: true), to: dest)]
        }

        // 4th expiration (120 s): declare half-open, send Close Advice (0x85) per Fig. 12-6, and tear down.
        return sendCloseAdviceAndClose(error: .connectionTimedOut)
    }

    /// Called when the attention retransmit timer expires.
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

    /// Called when the Forward Reset retransmit timer expires.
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
                // Address filter rejected responder (Inside AppleTalk Fig. 12-19).
                let denial = ADSPPacket.openDenial(destinationConnID: packet.header.sourceConnID)
                transitionToClosed()
                return [.send(packet: denial, to: source), .closed(.connectionDenied)]
            }

            // Adopt responder's actual source address (supports alternate-socket handoff, Fig. 12-17).
            establishRemoteParameters(from: packet.header, openParameters: params, source: source)
            state = .open
            probeMissedCount = 0
            let ack = makeOpenPacket(code: .openAck, dstConnID: remoteConnID, firstByteSeq: firstRtmtSeq)
            return [.send(packet: ack, to: source), .opened]

        case .openRequest:
            // Simultaneous open (Inside AppleTalk Fig. 12-9 & Fig. 12-13).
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
            // Retransmitted OpenReq while still waiting for OpenAck (Fig. 12-12): re-send OpenReqAck.
            guard packet.header.sourceConnID == remoteConnID else { return [] }
            let reply = makeOpenPacket(code: .openRequestAndAck, dstConnID: remoteConnID, firstByteSeq: sendSeq)
            return [.send(packet: reply, to: source)]

        default:
            return []
        }
    }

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

    private mutating func handleIncomingWhileOpen(
        _ packet: ADSPPacket,
        from source: AppleTalkAddress
    ) -> [ADSPAction] {
        // Strict filtering by (RemAddr, RemConnID) per Ch. 12 p. 12-6.
        guard source == remoteAddress, packet.header.sourceConnID == remoteConnID else {
            return []
        }

        // Any valid packet on this connection resets the probe timer (p. 12-5).
        probeMissedCount = 0

        // Attention packets use an independent sequence space and MUST NOT update data-stream
        // FirstRtmtSeq or SendWdwSeq (p. 12-20).
        if packet.header.descriptor.isAttention {
            return handleIncomingAttention(packet, from: source)
        }

        // Handle retransmitted OpenReq / OpenReqAck arriving when already open (Figs. 12-15 & 12-16).
        if case .open = packet.body, let code = packet.header.descriptor.controlCode {
            return handleRetransmittedOpenWhileOpen(code: code, packet: packet, from: source)
        }

        var actions: [ADSPAction] = []

        // 1. Every non-attention packet carries implicit ACK and window update, even if its
        //    payload is out of sequence (Ch. 12 p. 12-8).
        let (ackAdvanced, windowExpanded) = processAckAndWindow(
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
                    // AckRequest (Probe 0xC0) is answered in step 3 below.
                    break

                case .closeAdvice:
                    // Verify Close Connection Advice is sequenced (Ch. 12 p. 12-39).
                    let closeSeq = packet.header.firstByteSeq
                    if closeSeq == recvSeq {
                        isPeerClosed = true
                        transitionToClosed()
                        actions.append(.closed(nil))
                        return actions
                    } else if ADSPSequence.greaterThan(closeSeq, recvSeq) {
                        // Arrived ahead of delayed data packets; defer until recvSeq catches up.
                        pendingPeerCloseSeq = closeSeq
                    }

                case .forwardReset:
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
                    // Always reply with Forward Reset Ack carrying current RecvSeq, even if
                    // out of range (Ch. 12 p. 12-10).
                    let ack = makeControlPacket(.forwardResetAck, ackRequest: false)
                    actions.append(.send(packet: ack, to: source))
                    sentImmediateReply = true

                case .forwardResetAck:
                    if pendingForwardResetSeq != nil {
                        // Valid iff SendSeq <= PktNextRecvSeq <= SendWdwSeq + 1 (p. 12-10).
                        if ADSPSequence.inClosedRange(packet.header.nextRecvSeq, from: sendSeq, to: sendWindowEnd) {
                            pendingForwardResetSeq = nil
                            actions.append(.forwardResetAcknowledged)
                        }
                    }

                case .retransmitAdvice:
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
                        )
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

        // Check if deferred peer Close Advice has now been reached by in-order data.
        if let closeSeq = pendingPeerCloseSeq, recvSeq == closeSeq {
            pendingPeerCloseSeq = nil
            isPeerClosed = true
            // Respond to AckRequest before closing if needed.
            if packet.header.descriptor.isAckRequest && !sentImmediateReply {
                actions.append(.send(packet: makeControlPacket(.probeOrAck, ackRequest: false), to: source))
            }
            transitionToClosed()
            actions.append(.closed(nil))
            return actions
        }

        // Check if a graceful local close has now drained all unacked send data.
        if state == .closing && isSendQueueEmpty {
            actions.append(contentsOf: sendCloseAdviceAndClose(error: nil))
            return actions
        }

        // 3. Flush newly unblocked outbound data (which also piggybacks our updated ACK/window).
        if windowExpanded || (pendingForwardResetSeq == nil && hasUnsentSendData) {
            let flushActions = flushUnsentData()
            if !flushActions.isEmpty {
                actions.append(contentsOf: flushActions)
                sentImmediateReply = true
            }
        }

        // 4. Honor AckRequest (0x40) immediately even if incoming data was discarded (p. 12-12).
        if packet.header.descriptor.isAckRequest && !sentImmediateReply {
            actions.append(.send(packet: makeControlPacket(.probeOrAck, ackRequest: false), to: source))
        }

        return actions
    }

    private mutating func handleRetransmittedOpenWhileOpen(
        code: ADSPControlCode,
        packet: ADSPPacket,
        from source: AppleTalkAddress
    ) -> [ADSPAction] {
        guard code == .openRequest || code == .openRequestAndAck else { return [] }
        // Inside AppleTalk Figs. 12-15 & 12-16: compare PktFirstByteSeq with RecvSeq.
        guard packet.header.firstByteSeq == recvSeq else {
            // We have already received data from the peer; late duplicate, discard.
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
            ))
        }
        return actions
    }

    private mutating func handleIncomingAttention(
        _ packet: ADSPPacket,
        from source: AppleTalkAddress
    ) -> [ADSPAction] {
        var actions: [ADSPAction] = []

        // Both Attention Data (0x50) and Attention Ack (0x90) may acknowledge our in-flight
        // attention message via PktAttnRecvSeq == AttnSendSeq + 1 (Ch. 12 p. 12-22).
        if inFlightAttention != nil && packet.header.nextRecvSeq == (attnSendSeq &+ 1) {
            attnSendSeq &+= 1
            inFlightAttention = nil
            actions.append(.attentionAcknowledged)
        }

        if case .attention(let msg) = packet.body {
            if packet.header.firstByteSeq == attnRecvSeq {
                attnRecvSeq &+= 1
                actions.append(.attentionReceived(msg))
            }
            // Always send Attention Ack (0x90) in response to Attention Data (0x50) because
            // AckRequest is set — handles both fresh acceptance and lost-ACK retransmits.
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

    private mutating func handleIncomingData(
        firstByteSeq pktSeq: UInt32,
        payload: Data,
        eom: Bool,
        from source: AppleTalkAddress
    ) -> (actions: [ADSPAction], sentRetransmitAdvice: Bool) {
        let pktLen = UInt32(payload.count) &+ (eom ? 1 : 0)
        guard pktLen > 0 else {
            return ([], false)
        }

        let pktEnd = pktSeq &+ pktLen
        let windowEnd = recvSeq &+ UInt32(recvWindow)

        // Entirely before RecvSeq (old duplicate) -> discard.
        if ADSPSequence.lessThanOrEqual(pktEnd, recvSeq) {
            return ([], false)
        }
        // Entirely at or past receive window -> discard.
        if ADSPSequence.greaterThanOrEqual(pktSeq, windowEnd) {
            return ([], false)
        }
        // Overflows receive window -> discard per Ch. 12 p. 12-9.
        if ADSPSequence.greaterThan(pktEnd, windowEnd) {
            return ([], false)
        }

        // Trim any prefix overlapping already-received sequence numbers.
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

        // Out-of-order segment within receive window: buffer for reassembly.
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

    private mutating func insertOutOfOrder(_ segment: OutOfOrderSegment) {
        // Avoid storing exact duplicates.
        if outOfOrderBuffer.contains(where: { $0.seq == segment.seq && $0.seqLength >= segment.seqLength }) {
            return
        }
        if outOfOrderBuffer.count >= Self.maxOutOfOrderSegments {
            // Drop the segment farthest ahead of recvSeq if buffer is saturated.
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

    private mutating func processAckAndWindow(
        nextRecvSeq: UInt32,
        recvWindow: UInt16
    ) -> (ackAdvanced: Bool, windowExpanded: Bool) {
        var ackAdvanced = false
        // Only accept PktNextRecvSeq in [FirstRtmtSeq, SendSeq] (Ch. 12 p. 12-8).
        if ADSPSequence.inClosedRange(nextRecvSeq, from: firstRtmtSeq, to: sendSeq) {
            if nextRecvSeq != firstRtmtSeq {
                trimSendQueue(through: nextRecvSeq)
                firstRtmtSeq = nextRecvSeq
                ackAdvanced = true
            }
        }
        let windowExpanded = updateSendWindow(nextRecvSeq: nextRecvSeq, recvWindow: recvWindow)
        return (ackAdvanced, windowExpanded)
    }

    @discardableResult
    private mutating func updateSendWindow(nextRecvSeq: UInt32, recvWindow: UInt16) -> Bool {
        let candidateEnd = nextRecvSeq &+ UInt32(recvWindow)
        // ADSP never shrinks the send window (Ch. 12 p. 12-9).
        if ADSPSequence.greaterThan(candidateEnd, sendWindowEnd) {
            sendWindowEnd = candidateEnd
            return true
        }
        return false
    }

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

    private mutating func flushUnsentData() -> [ADSPAction] {
        guard (state == .open || state == .closing),
              pendingForwardResetSeq == nil,
              let dest = remoteAddress else {
            return []
        }

        var actions: [ADSPAction] = []
        var cursor = sendSeq

        while cursor != nextEnqueueSeq {
            let avail = ADSPSequence.distance(from: cursor, to: sendWindowEnd)
            guard avail > 0 else { break }

            guard let built = extractPacket(startingAt: cursor, maxSeqUnits: Int(avail)) else {
                break
            }

            let nextCursor = cursor &+ built.consumedSeqUnits
            let hitsWindowLimit = nextCursor == sendWindowEnd
            let finishesBurst = nextCursor == nextEnqueueSeq
            let requestAck = hitsWindowLimit || finishesBurst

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

    private mutating func buildRetransmitActions(
        from startSeq: UInt32,
        to destination: AppleTalkAddress,
        maxPackets: Int
    ) -> [ADSPAction] {
        // Retransmit up to sendSeq (or sendWindowEnd if window grew and we can coalesce).
        let upperBound = ADSPSequence.lessThan(sendWindowEnd, sendSeq) ? sendWindowEnd : sendSeq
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
            let isLast = idx == packets.count - 1
            let pkt = makeDataPacket(
                firstByteSeq: item.seq,
                payload: item.payload,
                ackRequest: isLast,
                eom: item.eom
            )
            actions.append(.send(packet: pkt, to: destination))
        }
        return actions
    }

    /// Build a single ADSP data packet starting at `cursor`, coalescing adjacent
    /// segments up to `min(572, maxSeqUnits)` bytes and respecting EOM boundaries
    /// (where EOM consumes 1 sequence unit and terminates the packet).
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

                // If we did not reach the end of this segment's bytes, packet is full.
                if take < dataBytesLeft {
                    break
                }
            }

            // Now `pos` is at the EOM position (if this segment carries an EOM).
            if seg.eom {
                if remainingBudget >= 1 {
                    eom = true
                    pos &+= 1
                    remainingBudget -= 1
                }
                // Stop at EOM boundary whether or not we had budget for the EOM itself:
                // bytes after EOM must never overtake the EOM.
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

    private mutating func establishRemoteParameters(
        from header: ADSPHeader,
        openParameters params: ADSPOpenParameters,
        source: AppleTalkAddress
    ) {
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
        firstRtmtSeq = sendSeq
        nextEnqueueSeq = sendSeq
        // Note: deliveredQueue is intentionally preserved so the local application
        // can finish reading any already-received in-order bytes before seeing EOF.
    }
}
