// AFPFuseReconnect.swift
// AFPFuse
//
// Transport/session loss detection and single-flight auto-reconnect controller
// with bounded exponential backoff for resilient Linux FUSE AFP mounts.

public import Foundation
import AFPProtocol

/// Credentials used by `AFPFuseFileSystem` to automatically re-authenticate and
/// reopen its AFP volume after a transient transport or session disconnect.
///
/// Per *Inside AppleTalk, 2nd Ed.* Ch. 13 (`FPLogin` / `FPOpenVol`, pp. 13-43,
/// 13-65) and *AFP 2.1* (`FPOpenVol` password parameter), AFP sessions and open
/// volume handles are bound to a single ASP/DSI session and cannot be resumed
/// after session closure (`kFPSessClsd = -5022`). Re-establishing a dropped FUSE
/// mount therefore requires re-authenticating the user (or guest UAM) and calling
/// `FPOpenVol` again with the original volume password if one was required.
public struct AFPFuseReconnectCredentials: Sendable, Equatable {
    /// AFP login username (ignored when `isGuest == true`).
    public let username: String
    /// AFP login password (ignored when `isGuest == true`).
    public let password: String
    /// Whether to authenticate with the `"No User Authent"` guest UAM.
    public let isGuest: Bool
    /// Optional AFP volume password passed to `FPOpenVol` (*Inside AppleTalk*, p. 13-65).
    public let volumePassword: String?

    /// Creates reconnect credentials for an `AFPFuseFileSystem` instance.
    public init(
        username: String = "",
        password: String = "",
        isGuest: Bool = true,
        volumePassword: String? = nil
    ) {
        self.username = username
        self.password = password
        self.isGuest = isGuest
        self.volumePassword = volumePassword
    }
}

/// Bounded retry and exponential backoff configuration for FUSE auto-reconnect.
///
/// Linux kernel FUSE request threads block on `/dev/fuse` replies until either a
/// reply is written or the mount is detached (`Documentation/filesystems/fuse.rst`).
/// Bounding both attempt count and per-attempt backoff ensures transient network
/// flaps recover automatically without stalling VFS callers indefinitely.
public struct AFPFuseReconnectPolicy: Sendable, Equatable {
    /// Maximum number of consecutive reconnect attempts per single-flight recovery.
    public let maxAttempts: Int
    /// Backoff delay before the first reconnect attempt (attempt 1).
    public let initialBackoff: Duration
    /// Upper bound on the exponentially doubled backoff delay.
    public let maxBackoff: Duration

    /// Default policy: 3 attempts starting at 250ms, doubling up to 2s.
    public static let `default` = AFPFuseReconnectPolicy(
        maxAttempts: 3,
        initialBackoff: .milliseconds(250),
        maxBackoff: .seconds(2)
    )

    /// Creates a bounded reconnect policy, clamping `maxAttempts >= 1` and non-negative durations.
    public init(
        maxAttempts: Int = 3,
        initialBackoff: Duration = .milliseconds(250),
        maxBackoff: Duration = .seconds(2)
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.initialBackoff = initialBackoff < .zero ? .zero : initialBackoff
        self.maxBackoff = maxBackoff < self.initialBackoff ? self.initialBackoff : maxBackoff
    }

    /// Computes the bounded exponential backoff delay before a 1-indexed attempt.
    ///
    /// Uses `min(initialBackoff * 2^(attempt - 1), maxBackoff)` and clamps the
    /// shift exponent to `0...16` to prevent integer overflow on large attempt indices.
    public func backoffDuration(forAttempt attempt: Int) -> Duration {
        guard initialBackoff > .zero else { return .zero }
        // Clamp exponent to 16 (65536x) before shifting so `1 << exponent` never overflows.
        let exponent = max(0, min(attempt - 1, 16))
        let factor = Double(1 << exponent)
        let scaled = initialBackoff * factor
        return scaled > maxBackoff ? maxBackoff : scaled
    }
}

/// Retry policy applied after a successful single-flight reconnect, matching
/// macOS `AfterTalkFS` (`AFPVolume.RetryOnReconnect`) crash-consistency rules.
///
/// AFP/DSI and AFP/ASP transactions do not provide cross-session idempotency
/// tokens once the session closes (*Inside AppleTalk, 2nd Ed.* Ch. 11, pp. 11-6–11-9).
/// Read-only/metadata calls may be safely repeated on the new session, whereas
/// mutating calls whose in-flight server execution is unknown must report `EIO`
/// once while still leaving the freshly reconnected session usable for subsequent calls.
public enum AFPFuseRetryPolicy: Sendable, Equatable {
    /// Idempotent metadata or read operation: safe to transparently repeat once reconnected.
    case safeToRepeat
    /// Mutating operation whose server-side application before disconnect is uncertain:
    /// heal the session and clear stale forks, then return `EIO` for the in-flight mutation.
    case mustNotRepeat
}

/// Errors produced by `AFPFuseReconnectController` and `AFPFuseFileSystem` recovery.
public enum AFPFuseReconnectError: Error, LocalizedError, Sendable, Equatable {
    /// Auto-reconnect was invoked on a mount configured without `AFPFuseReconnectCredentials`.
    case reconnectDisabled
    /// All bounded reconnect attempts failed; subsequent FUSE requests may try again later.
    case reconnectExhausted(attempts: Int, lastErrorDescription: String)
    /// The transport dropped during a non-idempotent mutation (`AFPFuseRetryPolicy.mustNotRepeat`);
    /// the session was reconnected, and the caller receives `-EIO` per POSIX error semantics.
    case connectionLostDuringMutation

    /// Human-readable description suitable for logging and diagnostics.
    public var errorDescription: String? {
        switch self {
        case .reconnectDisabled:
            return "Auto-reconnect is not configured for this FUSE mount."
        case .reconnectExhausted(let attempts, let detail):
            return "Failed to reconnect AFP session after \(attempts) attempt(s): \(detail)"
        case .connectionLostDuringMutation:
            return "Connection dropped while a filesystem modification was in progress."
        }
    }
}

/// Transport/session loss error classifier shared across FUSE operations and tests.
///
/// Distinguishes transport-level failures (TCP/DSI closure, ASP/ATP timeout,
/// POSIX socket errors, and AFP session-termination codes) from normal AFP
/// filesystem result codes (*Inside AppleTalk, 2nd Ed.* Ch. 13, Table 13-1 /
/// Appendix B, pp. 13-96–13-102) such as `kFPEOFErr (-5009)`, `kFPObjectNotFound (-5018)`,
/// or `kFPAccessDenied (-5000)`, which must be mapped directly to Linux `errno`
/// without tearing down a healthy session.
public enum AFPFuseReconnect {
    /// Returns `true` when `error` represents a transport, socket, DSI, or ASP session loss
    /// that should trigger automatic reconnection rather than a normal AFP filesystem error.
    public static func isConnectionLossError(_ error: any Error) -> Bool {
        // 1. DSI-over-TCP framing/session errors (Apple Filing Protocol Reference, DSI Ch. 1).
        if let dsiError = error as? DSIError {
            switch dsiError {
            case .connectionClosed, .sessionClosed, .notConnected,
                 .connectionCancelled, .incompleteRead, .timeout:
                return true
            case .alreadyConnected, .invalidHeader, .unknownCommand:
                return false
            }
        }

        // 2. AppleTalk ATP transaction timeout after exhausting retries (Inside AppleTalk Ch. 9 & 11).
        if error is ATPResponseTimeout {
            return true
        }

        // 3. AFP-level errors: check explicitly BEFORE any string fallback so normal AFP
        //    result codes (especially `kFPEOFErr = -5009`, "End of file") are never mistaken
        //    for socket/transport EOF.
        if let afpError = error as? AFPError {
            switch afpError {
            case .notConnected, .connectionFailed:
                return true
            case .afpError(let code, _):
                // Only AFP result codes signifying session/server loss (Inside AppleTalk Ch. 13):
                // kFPSessClsd (-5022), kFPServerGoingDown (-5027), kFPNoServer (-5016).
                switch AFPResultCode(rawValue: code) {
                case .sessClsd, .serverGoingDown, .noServer:
                    return true
                default:
                    return false
                }
            case .protocolError(let message):
                // ASPClient throws AFPError.protocolError("ASP session not open") /
                // "ASP client not configured" when an ASP session closes underneath a request.
                let lower = message.lowercased()
                return lower.contains("asp session not open")
                    || lower.contains("asp client not configured")
                    || lower.contains("session closed")
                    || lower.contains("connection closed")
                    || lower.contains("not connected")
                    || lower.contains("broken pipe")
                    || lower.contains("connection reset")
            case .authenticationFailed, .cleartextPasswordRequired, .unsupportedVersion, .unsupportedUAM, .readOnlyMode:
                return false
            }
        }

        // 4. POSIX / BSD socket disconnect errors (errno(3)).
        if let posixError = error as? POSIXError {
            return isConnectionLossPOSIXCode(posixError.code)
        }

        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain,
           let posixCode = POSIXErrorCode(rawValue: Int32(nsError.code)) {
            return isConnectionLossPOSIXCode(posixCode)
        }

        // 5. Fallback for SwiftNIO ChannelError / NIOConnectionError and lower-level I/O wrappers
        //    that don't conform to DSIError/AFPError/POSIXError directly.
        let desc = String(describing: error).lowercased()
        return desc.contains("channelerror")
            || desc.contains("ioonclosedchannel")
            || desc.contains("nioconnectionerror")
            || desc.contains("broken pipe")
            || desc.contains("connection reset")
            || desc.contains("connection closed")
            || desc.contains("session closed")
            || desc.contains("not connected")
            || desc.contains("timed out")
            || desc.contains("timeout")
            || desc.contains("end of file")
            || desc.contains("unexpected eof")
    }

    /// Classifies POSIX `errno(3)` codes that indicate a broken or unreachable transport socket.
    private static func isConnectionLossPOSIXCode(_ code: POSIXErrorCode) -> Bool {
        switch code {
        case .ECONNRESET, .ECONNABORTED, .ENOTCONN, .EPIPE,
             .ENETDOWN, .ENETRESET, .ETIMEDOUT, .ESHUTDOWN,
             .ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH:
            return true
        default:
            return false
        }
    }
}

/// Result produced by a completed single-flight reconnect.
///
/// Carries the monotonically increasing `generation` counter alongside the newly
/// opened session state (for `AFPFuseFileSystem`, the newly assigned AFP `volumeID`)
/// so callers returning concurrently can apply state updates idempotently.
public struct AFPFuseReconnectOutcome<Value: Sendable>: Sendable {
    /// Monotonically increasing reconnect generation number (starts at 1 after first recovery).
    public let generation: UInt64
    /// Reconnected session state returned by the `perform` closure (e.g., new AFP `volumeID`).
    public let value: Value

    /// Creates a reconnect outcome for a completed recovery flight.
    public init(generation: UInt64, value: Value) {
        self.generation = generation
        self.value = value
    }
}

/// Serializes concurrent FUSE reconnect attempts into a single flight with
/// generation deduplication and bounded exponential backoff.
///
/// Invariant: at most one `perform` reconnect flight executes at a time. Callers
/// that fail concurrently on the same stale `seenGeneration` either await the
/// active `inFlightTask` or—if the flight already completed before they entered
/// the actor—immediately receive the cached outcome for the newer generation
/// without triggering a duplicate disconnect/reconnect cycle.
public actor AFPFuseReconnectController<Value: Sendable> {
    /// Injectable delay function (`Task.sleep(for:)` in production, instant spy in tests).
    public typealias SleepFunction = @Sendable (Duration) async throws -> Void

    /// Bounded retry and backoff policy governing each reconnect flight.
    public let policy: AFPFuseReconnectPolicy
    private let sleep: SleepFunction

    private var generation: UInt64 = 0
    private var lastValue: Value?
    private var totalReconnects: Int = 0
    private var totalAttempts: Int = 0
    private var inFlightID: UInt64 = 0
    private var inFlightTask: Task<AFPFuseReconnectOutcome<Value>, any Error>?

    /// Creates a single-flight reconnect controller with the specified `policy` and `sleep` clock.
    public init(
        policy: AFPFuseReconnectPolicy = .default,
        sleep: @escaping SleepFunction = { try await Task.sleep(for: $0) }
    ) {
        self.policy = policy
        self.sleep = sleep
    }

    /// Current monotonically increasing reconnect generation (0 before any reconnect).
    public var currentGeneration: UInt64 { generation }

    /// Total number of reconnect flights that completed successfully.
    public var reconnectCount: Int { totalReconnects }

    /// Total number of individual `perform` attempts executed across all flights.
    public var attemptCount: Int { totalAttempts }

    /// Ensures the session has reconnected past `seenGeneration`.
    ///
    /// - Parameters:
    ///   - seenGeneration: The generation observed by the caller *before* its AFP request failed.
    ///   - perform: Async closure that disconnects, reconnects, re-authenticates, and reopens state.
    /// - Returns: The `AFPFuseReconnectOutcome` for the healed session generation.
    /// - Throws: `AFPFuseReconnectError.reconnectExhausted` if all `policy.maxAttempts` fail,
    ///   or `CancellationError` if cancelled while sleeping or executing.
    public func reconnect(
        seenGeneration: UInt64,
        perform: @escaping @Sendable () async throws -> Value
    ) async throws -> AFPFuseReconnectOutcome<Value> {
        // Generation deduplication: if another caller already completed a reconnect after
        // `seenGeneration` (e.g., while this task was suspended awaiting its failed AFP call),
        // reuse the healed session immediately instead of tearing it down again.
        if generation > seenGeneration, let cached = lastValue {
            return AFPFuseReconnectOutcome(generation: generation, value: cached)
        }

        // Single-flight coalescing: join the active reconnect flight if one is already running.
        if let existing = inFlightTask {
            return try await existing.value
        }

        inFlightID &+= 1
        let flightID = inFlightID
        let policy = self.policy
        let sleep = self.sleep

        let task = Task<AFPFuseReconnectOutcome<Value>, any Error> {
            var lastError: (any Error)?
            for attempt in 1...policy.maxAttempts {
                try Task.checkCancellation()
                let delay = policy.backoffDuration(forAttempt: attempt)
                if delay > .zero {
                    try await sleep(delay)
                }
                self.recordAttempt()
                do {
                    let value = try await perform()
                    return self.recordSuccess(value: value)
                } catch {
                    if error is CancellationError {
                        throw error
                    }
                    lastError = error
                }
            }
            let detail = lastError?.localizedDescription ?? "Unknown connection error"
            throw AFPFuseReconnectError.reconnectExhausted(
                attempts: policy.maxAttempts,
                lastErrorDescription: detail
            )
        }

        inFlightTask = task
        do {
            let outcome = try await task.value
            // Clear only if this flight is still the active slot, preventing a reentrant
            // race from clearing a subsequent flight.
            if inFlightID == flightID {
                inFlightTask = nil
            }
            return outcome
        } catch {
            if inFlightID == flightID {
                inFlightTask = nil
            }
            throw error
        }
    }

    /// Increments the diagnostic attempt counter on the actor.
    private func recordAttempt() {
        totalAttempts += 1
    }

    /// Advances the generation counter, caches the newly opened state, and returns the outcome.
    private func recordSuccess(value: Value) -> AFPFuseReconnectOutcome<Value> {
        generation &+= 1
        totalReconnects += 1
        lastValue = value
        return AFPFuseReconnectOutcome(generation: generation, value: value)
    }
}
