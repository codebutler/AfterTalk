// ADSPError.swift
// AppleTalkCore
//
// Error types and timing/buffer configuration for ADSP connections and listeners
// per *Inside AppleTalk, Second Edition* (1990), Chapter 12 ("AppleTalk Data
// Stream Protocol", pp. 12-1–12-39).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Errors surfaced by ``ADSPConnection`` and ``ADSPListener`` across connection
/// opening, reliable streaming, attention delivery, and teardown (*Inside AppleTalk,
/// Second Edition*, Ch. 12).
public enum ADSPError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The connection has been closed (locally, via remote Close Connection Advice `0x85`,
    /// or because the underlying DDP transport closed; "Connection closing", pp. 12-38–12-39).
    case connectionClosed

    /// The remote end rejected the connection request with an Open Connection Denial (`0x84`)
    /// or the responder failed the client's address filter ("Connection-opening dialog",
    /// Fig. 12-10 p. 12-27; "Connection-opening filters", Figs. 12-18 & 12-19 pp. 12-36–12-38).
    case connectionDenied

    /// The connection was declared half-open and torn down after unanswered keepalive probes
    /// ("Half-open connections and the connection timer", p. 12-5; Fig. 12-6 p. 12-19).
    case connectionTimedOut

    /// The open-connection handshake exhausted its retry budget without completing
    /// ("Error recovery in the connection-opening dialog", p. 12-30, Fig. 12-14 p. 12-32).
    case openTimedOut

    /// The remote end advertised an ADSP version other than `0x0100`
    /// ("Open-connection Control packet format", p. 12-28).
    case versionMismatch(UInt16)

    /// The requested operation is invalid in the connection's current state.
    case invalidState(String)

    /// Client Attention code is outside `0x0000...0xEFFF` (`0xF000...0xFFFF` is reserved by
    /// Apple; "Attention messages", p. 12-19).
    case invalidAttentionCode(UInt16)

    /// Client Attention data exceeds ``ADSPConstants/maxAttentionDataSize`` (570 bytes;
    /// "Attention messages", p. 12-19, Fig. 12-7 p. 12-20).
    case attentionDataTooLarge(Int)

    /// The ``ADSPListener`` was closed while awaiting an incoming connection.
    case listenerClosed

    /// Pending outbound data was discarded by a local Forward Reset (`0x86`) before
    /// acknowledgment ("Forward resets", pp. 12-9–12-10).
    case forwardReset

    /// A wire-format encoding or decoding error occurred.
    case wireError(ADSPWireError)

    public var description: String {
        switch self {
        case .connectionClosed:
            "ADSP connection closed"
        case .connectionDenied:
            "ADSP connection denied by remote peer"
        case .connectionTimedOut:
            "ADSP connection timed out (no response to probes)"
        case .openTimedOut:
            "ADSP open handshake timed out"
        case .versionMismatch(let version):
            "ADSP version mismatch: remote advertised 0x\(version.hex(4)), expected 0x\(ADSPConstants.protocolVersion.hex(4))"
        case .invalidState(let detail):
            "ADSP invalid state: \(detail)"
        case .invalidAttentionCode(let code):
            "ADSP attention code 0x\(code.hex(4)) is reserved (must be 0x0000...0xEFFF)"
        case .attentionDataTooLarge(let count):
            "ADSP attention data too large: \(count) bytes (max \(ADSPConstants.maxAttentionDataSize))"
        case .listenerClosed:
            "ADSP listener closed"
        case .forwardReset:
            "ADSP outbound data discarded by Forward Reset"
        case .wireError(let err):
            err.description
        }
    }
}

#if !os(WASI)
extension ADSPError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

/// Timing and buffer configuration for ADSP connections and listeners.
///
/// Defaults match *Inside AppleTalk, Second Edition*, Chapter 12 and verified Classic Mac OS
/// System 7.6.1 `.DSP` (`DRVR:126`, `FUN_0000238e`, `FUN_000019a4`, `FUN_00000f5c`) & Open
/// Transport 1.1.2 `OTLib$adsp` (`CD30:30`, `FUN_10002b8c`):
/// - Connection probe timer: 30 s interval (`0xB4` × 1/6 s), 4 expirations (3 probes + teardown
///   at 120 s; "Half-open connections and the connection timer", p. 12-5; Figs. 12-5 & 12-6).
/// - Initial data retransmit interval: `5.0 s` (`0x1E` × 1/6 s in `.DSP` `FUN_0000238e`),
///   dynamically updated via Jacobson SRTT/RTTVAR estimation (`.DSP` `FUN_000019a4`,
///   `OTLib$adsp` `FUN_10002b8c`) with adaptive congestion window (`1...50` packets).
/// - Receive buffer window: 16-bit byte count (`1...65535`; "Flow control and windows", p. 12-9).
/// - Open retry interval and count are client-specified ("Error recovery in the
///   connection-opening dialog", p. 12-30).
///
/// Tests may inject shorter `Duration` values or wider initial congestion windows for
/// deterministic, fast verification.
public struct ADSPConfiguration: Sendable, Equatable {
    /// Interval between keepalive Probes (`0xC0`) when no packet is received from the peer
    /// ("Half-open connections and the connection timer", p. 12-5; `.DSP` `FUN_0000238e`: 30 s).
    public var probeInterval: Duration

    /// Number of consecutive probe-timer expirations before declaring the connection
    /// half-open, sending Close Connection Advice (`0x85`), and tearing down
    /// (p. 12-5 & Fig. 12-6 p. 12-19; `.DSP` `FUN_00000f5c` default: 4, teardown at 2 minutes).
    public var maxProbeRetries: Int

    /// Initial interval before retransmitting unacknowledged data (starting at `FirstRtmtSeq`;
    /// "Error recovery and acknowledgments", p. 12-8) or probing a zero remote receive window.
    /// Defaults to `5.0 s` (`0x1E` × 1/6 s in `.DSP` `FUN_0000238e`) and adapts dynamically via
    /// Jacobson SRTT/RTTVAR (`.DSP` `FUN_000019a4`, `OTLib$adsp` `FUN_10002b8c`).
    public var retransmitInterval: Duration

    /// Lower bound on the dynamically computed retransmission timeout (`RTO`).
    /// Defaults to `min(retransmitInterval, .milliseconds(167))` (one 1/6 s `.DSP` tick) so
    /// fast test configurations with small `retransmitInterval` are not clamped upwards.
    public var minRetransmitInterval: Duration

    /// Upper bound on the dynamically backed-off retransmission timeout (`RTO`).
    /// Defaults to `max(retransmitInterval, .seconds(60))`.
    public var maxRetransmitInterval: Duration

    /// Initial adaptive congestion window in ADSP data packets (`1` packet per `.DSP`
    /// `FUN_000019a4` / `OTLib$adsp` `FUN_10002b8c`, growing by 1 per cleanly ACKed burst).
    public var initialCongestionWindowPackets: Int

    /// Maximum adaptive congestion window in ADSP data packets (`50` packets per `.DSP`
    /// `FUN_000019a4` & `OTLib$adsp` `CD30:30` `FUN_10002b8c`).
    public var maxCongestionWindowPackets: Int

    /// Interval between Open Connection Request / Open Request+Ack retransmissions
    /// ("Error recovery in the connection-opening dialog", p. 12-30, Figs. 12-12 & 12-13).
    public var openRetryInterval: Duration

    /// Maximum number of open-handshake retries before failing with ``ADSPError/openTimedOut``
    /// (p. 12-30, Fig. 12-14 p. 12-32).
    public var maxOpenRetries: Int

    /// Interval before retransmitting an unacknowledged Attention message (`0x50`;
    /// "Attention messages", p. 12-21).
    public var attentionRetransmitInterval: Duration

    /// Interval before retransmitting an unacknowledged Forward Reset (`0x86`;
    /// "Forward resets", p. 12-10).
    public var forwardResetRetransmitInterval: Duration

    /// Maximum time a graceful ``ADSPConnection/close(abort:)`` waits to drain unacknowledged
    /// send data before transmitting Close Connection Advice (`0x85`; "Connection closing",
    /// pp. 12-38–12-39).
    public var closeDrainTimeout: Duration

    /// Local receive buffer capacity advertised via 16-bit `PktRecvWdw` (`1...65535` bytes;
    /// "Flow control and windows", p. 12-9).
    public var receiveBufferSize: UInt16

    /// Maximum unsent + unacknowledged sequence units buffered locally before
    /// ``ADSPConnection/send(_:eom:)`` suspends for backpressure.
    public var maxSendBufferSize: Int

    /// Number of consecutive out-of-order Data packets received before emitting
    /// Retransmit Advice (`0x88`; "Control packets", p. 12-15; `.DSP` `FUN_0000238e`: `badSeqMax = 3`).
    public var retransmitAdviceThreshold: Int

    /// Maximum number of unread incoming Attention messages buffered locally before
    /// discarding new arrivals without advancing `AttnRecvSeq` so the peer retries
    /// ("Attention messages", p. 12-21).
    public var maxBufferedAttentions: Int

    /// Create an ADSP configuration, clamping invalid bounds safely.
    public init(
        probeInterval: Duration = .seconds(30),
        maxProbeRetries: Int = 4,
        retransmitInterval: Duration = .seconds(5),
        minRetransmitInterval: Duration? = nil,
        maxRetransmitInterval: Duration? = nil,
        initialCongestionWindowPackets: Int = 1,
        maxCongestionWindowPackets: Int = 50,
        openRetryInterval: Duration = .seconds(2),
        maxOpenRetries: Int = 5,
        attentionRetransmitInterval: Duration = .seconds(1),
        forwardResetRetransmitInterval: Duration = .seconds(1),
        closeDrainTimeout: Duration = .seconds(5),
        receiveBufferSize: UInt16 = 16384,
        maxSendBufferSize: Int = 65536,
        retransmitAdviceThreshold: Int = 3,
        maxBufferedAttentions: Int = 8
    ) {
        self.probeInterval = probeInterval
        self.maxProbeRetries = max(1, maxProbeRetries)
        self.retransmitInterval = retransmitInterval
        let resolvedMin = minRetransmitInterval ?? min(retransmitInterval, .milliseconds(167))
        let resolvedMax = maxRetransmitInterval ?? max(retransmitInterval, .seconds(60))
        self.minRetransmitInterval = resolvedMin
        self.maxRetransmitInterval = max(resolvedMin, resolvedMax)
        let clampedMaxCwnd = max(1, maxCongestionWindowPackets)
        self.maxCongestionWindowPackets = clampedMaxCwnd
        self.initialCongestionWindowPackets = min(clampedMaxCwnd, max(1, initialCongestionWindowPackets))
        self.openRetryInterval = openRetryInterval
        self.maxOpenRetries = max(0, maxOpenRetries)
        self.attentionRetransmitInterval = attentionRetransmitInterval
        self.forwardResetRetransmitInterval = forwardResetRetransmitInterval
        self.closeDrainTimeout = closeDrainTimeout
        self.receiveBufferSize = max(1, receiveBufferSize)
        self.maxSendBufferSize = max(ADSPConstants.maxDataPayloadSize, maxSendBufferSize)
        self.retransmitAdviceThreshold = max(1, retransmitAdviceThreshold)
        self.maxBufferedAttentions = max(1, maxBufferedAttentions)
    }

    /// Standard Inside AppleTalk Chapter 12 & Classic `.DSP` defaults (30 s × 4 probe timer,
    /// 5.0 s initial RTO with Jacobson SRTT/RTTVAR, adaptive cwnd 1...50, 16 KB receive window).
    public static let standard = ADSPConfiguration()
}
