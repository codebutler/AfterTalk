// TashTalkHotplug.swift
// AppleTalkCore
//
// The state of a TashTalk serial link and how it recovers after an unplug (`lampmerchant/tashrouter #12`).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Hotplug & Reconnect Policy

/// Connection lifecycle state of a ``TashTalkService`` or `TashTalkRouterPort` serial link.
public enum TashTalkLinkState: Equatable, Hashable, Sendable {
    /// Port has not been opened or was explicitly closed.
    case disconnected
    /// Serial link is open, synchronized, and actively framing LocalTalk packets.
    case connected
    /// USB serial bridge disconnected or reset unexpectedly; attempting automatic recovery.
    case reconnecting(attempt: Int)
}

/// How often and how fast to reconnect to a TashTalk adapter that went away.
///
/// It may have been unplugged, bumped or power-cycled (`lampmerchant/tashrouter #12`).
public struct TashTalkHotplugPolicy: Equatable, Hashable, Sendable {
    /// Whether automatic reconnect recovery is enabled after an unexpected serial EOF/error.
    public var enabled: Bool
    /// Delay before the first reconnect attempt.
    public var initialRetryDelay: Duration
    /// Upper bound for exponential backoff between reconnect attempts.
    public var maxRetryDelay: Duration
    /// Maximum number of consecutive reconnect attempts before giving up (`nil` = retry until closed).
    public var maxRetries: Int?

    /// Default production hotplug policy: enabled, 500 ms → 5 s exponential backoff, unlimited retries.
    public static let `default` = TashTalkHotplugPolicy(
        enabled: true,
        initialRetryDelay: .milliseconds(500),
        maxRetryDelay: .seconds(5),
        maxRetries: nil
    )

    /// Disabled hotplug policy (surface serial disconnects immediately without retrying).
    public static let disabled = TashTalkHotplugPolicy(
        enabled: false,
        initialRetryDelay: .milliseconds(500),
        maxRetryDelay: .seconds(5),
        maxRetries: 0
    )

    /// Create a custom TashTalk hotplug recovery policy.
    public init(
        enabled: Bool = true,
        initialRetryDelay: Duration = .milliseconds(500),
        maxRetryDelay: Duration = .seconds(5),
        maxRetries: Int? = nil
    ) {
        self.enabled = enabled
        self.initialRetryDelay = initialRetryDelay
        self.maxRetryDelay = max(initialRetryDelay, maxRetryDelay)
        self.maxRetries = maxRetries
    }

    /// Compute the capped exponential backoff delay for 1-based reconnect `attempt`.
    public func retryDelay(forAttempt attempt: Int) -> Duration {
        let shift = min(max(0, attempt - 1), 6)
        let multiplier = Int64(1 << shift)
        let baseComps = initialRetryDelay.components
        let baseNanos = baseComps.seconds &* 1_000_000_000 &+ (baseComps.attoseconds / 1_000_000_000)
        let scaledNanos = baseNanos.multipliedReportingOverflow(by: multiplier).partialValue
        let candidate = Duration.nanoseconds(max(0, scaledNanos))
        return min(candidate, maxRetryDelay)
    }
}
