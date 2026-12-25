// ADSPError.swift
// AppleTalkCore
//
// Error types and timing/buffer configuration for ADSP connections and listeners.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// Errors surfaced by ADSP connections and listeners.
public enum ADSPError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The connection has been closed (locally or by the remote peer).
    case connectionClosed
    /// The remote end rejected the connection request with an Open Connection Denial.
    case connectionDenied
    /// The connection was torn down after unanswered probes (half-open timeout).
    case connectionTimedOut
    /// The open handshake failed after exhausting retry attempts.
    case openTimedOut
    /// The remote end advertised an incompatible ADSP protocol version.
    case versionMismatch(UInt16)
    /// The requested operation is invalid in the current connection state.
    case invalidState(String)
    /// Attention code is outside the client range `0x0000...0xEFFF`.
    case invalidAttentionCode(UInt16)
    /// Attention data exceeds `ADSPConstants.maxAttentionDataSize` (570 bytes).
    case attentionDataTooLarge(Int)
    /// The listener was closed while waiting to accept a connection.
    case listenerClosed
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

/// Timing and buffer configuration for ADSP connections.
///
/// Defaults match *Inside AppleTalk, Second Edition* Chapter 12 (30 s probe
/// timer, 4 probe intervals = 120 s half-open teardown). Tests may inject
/// shorter durations for fast deterministic verification.
public struct ADSPConfiguration: Sendable, Equatable {
    /// Interval between keepalive probes when idle (Inside AppleTalk p. 12-5 default: 30 s).
    public var probeInterval: Duration

    /// Number of probe timer expirations before declaring the connection half-open
    /// and tearing it down (Inside AppleTalk Fig. 12-5/12-6 default: 4, i.e., 3 probes + teardown on 4th).
    public var maxProbeRetries: Int

    /// Interval before retransmitting unacknowledged data (or probing a zero window).
    public var retransmitInterval: Duration

    /// Interval between Open Connection Request / OpenReqAck retransmissions.
    public var openRetryInterval: Duration

    /// Maximum number of open-handshake retries before giving up with `.openTimedOut`.
    public var maxOpenRetries: Int

    /// Interval before retransmitting an unacknowledged Attention message (`0x50`).
    public var attentionRetransmitInterval: Duration

    /// Interval before retransmitting an unacknowledged Forward Reset (`0x86`).
    public var forwardResetRetransmitInterval: Duration

    /// Maximum time `close(abort: false)` waits to drain unacknowledged send data
    /// before sending Close Connection Advice (`0x85`).
    public var closeDrainTimeout: Duration

    /// Local receive buffer capacity advertised via `PktRecvWdw` (1...65535 bytes).
    public var receiveBufferSize: UInt16

    /// Maximum unsent + unacknowledged sequence units buffered locally before
    /// `send(_:eom:)` applies async backpressure.
    public var maxSendBufferSize: Int

    /// Number of consecutive out-of-order data packets received before sending
    /// Retransmit Advice (`0x88`).
    public var retransmitAdviceThreshold: Int

    public init(
        probeInterval: Duration = .seconds(30),
        maxProbeRetries: Int = 4,
        retransmitInterval: Duration = .milliseconds(500),
        openRetryInterval: Duration = .seconds(2),
        maxOpenRetries: Int = 5,
        attentionRetransmitInterval: Duration = .seconds(1),
        forwardResetRetransmitInterval: Duration = .seconds(1),
        closeDrainTimeout: Duration = .seconds(5),
        receiveBufferSize: UInt16 = 16384,
        maxSendBufferSize: Int = 65536,
        retransmitAdviceThreshold: Int = 3
    ) {
        self.probeInterval = probeInterval
        self.maxProbeRetries = max(1, maxProbeRetries)
        self.retransmitInterval = retransmitInterval
        self.openRetryInterval = openRetryInterval
        self.maxOpenRetries = max(0, maxOpenRetries)
        self.attentionRetransmitInterval = attentionRetransmitInterval
        self.forwardResetRetransmitInterval = forwardResetRetransmitInterval
        self.closeDrainTimeout = closeDrainTimeout
        self.receiveBufferSize = max(1, receiveBufferSize)
        self.maxSendBufferSize = max(ADSPConstants.maxDataPayloadSize, maxSendBufferSize)
        self.retransmitAdviceThreshold = max(1, retransmitAdviceThreshold)
    }

    public static let standard = ADSPConfiguration()
}
