// ATPRetryPolicy.swift
// AfterTalk
//
// Pure structs and functions for ATP retry/timeout configuration
// These are network-independent and fully testable

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Configuration for ATP transaction retry behavior
///
/// ATP uses exactly-once (XO) semantics which allow safe retries.
/// This struct encapsulates the retry parameters and timeout calculation.
public struct ATPRetryPolicy: Sendable, Equatable {

    /// Maximum number of retry attempts (excluding the initial attempt)
    public let maxRetries: Int

    /// Base timeout in seconds for the first attempt
    public let baseTimeout: TimeInterval

    /// Timeout for the final attempt after all retries
    public let finalAttemptTimeout: TimeInterval

    /// Timeout multiplier strategy
    public let strategy: TimeoutStrategy

    /// How timeout increases with each retry
    public enum TimeoutStrategy: Sendable, Equatable {
        /// Timeout = base * (attempt + 1), e.g., 1s, 2s, 3s
        case linear

        /// Timeout = base * 2^attempt, e.g., 1s, 2s, 4s
        case exponential

        /// Constant timeout for all attempts
        case constant
    }

    /// Create a retry policy
    /// - Parameters:
    ///   - maxRetries: Maximum retry attempts (default: 3)
    ///   - baseTimeout: Base timeout in seconds (default: 1.0)
    ///   - finalAttemptTimeout: Final attempt timeout (default: 5.0)
    ///   - strategy: Timeout increase strategy (default: linear)
    public init(
        maxRetries: Int = 3,
        baseTimeout: TimeInterval = 1.0,
        finalAttemptTimeout: TimeInterval = 5.0,
        strategy: TimeoutStrategy = .linear
    ) {
        self.maxRetries = max(0, maxRetries)
        self.baseTimeout = max(0.1, baseTimeout)
        self.finalAttemptTimeout = max(baseTimeout, finalAttemptTimeout)
        self.strategy = strategy
    }

    /// Default policy: 3 retries with linear backoff (1s, 2s, 3s) + 5s final
    public static let `default` = ATPRetryPolicy()

    /// Retries every few seconds without end (ATP's "infinite retry count", Inside AppleTalk, 2nd Ed., Ch. 9). For
    /// requests that something else ends: ASP's Command and Write wait as long as the session lives (Ch. 11).
    public static let unlimited = ATPRetryPolicy(maxRetries: .max)

    /// Whether only the caller ends the retries.
    public var isUnlimited: Bool { maxRetries == .max }

    /// Aggressive policy for fast local networks
    public static let fast = ATPRetryPolicy(
        maxRetries: 2,
        baseTimeout: 0.5,
        finalAttemptTimeout: 2.0,
        strategy: .constant
    )

    /// Conservative policy for unreliable networks
    public static let conservative = ATPRetryPolicy(
        maxRetries: 5,
        baseTimeout: 2.0,
        finalAttemptTimeout: 10.0,
        strategy: .exponential
    )

    // MARK: - Timeout Calculation

    /// Calculate timeout for a given attempt number
    /// - Parameter attempt: Zero-based attempt number (0 = first attempt)
    /// - Returns: Timeout in seconds for this attempt
    public func timeout(forAttempt attempt: Int) -> TimeInterval {
        guard attempt < maxRetries else {
            // Final attempt uses fixed longer timeout
            return finalAttemptTimeout
        }

        switch strategy {
        case .linear:
            // 1s, 2s, 3s for attempts 0, 1, 2
            let growing = baseTimeout * Double(attempt + 1)
            return isUnlimited ? min(growing, finalAttemptTimeout) : growing
        case .exponential:
            // 1s, 2s, 4s for attempts 0, 1, 2
            let growing = baseTimeout * Double(sign: .plus, exponent: attempt, significand: 1)  // 2^attempt
            return isUnlimited ? min(growing, finalAttemptTimeout) : growing
        case .constant:
            return baseTimeout
        }
    }

    /// Total number of attempts (initial + retries + final)
    public var totalAttempts: Int {
        return isUnlimited ? .max : maxRetries + 1  // maxRetries + final attempt
    }

    /// Whether the given attempt is the final attempt
    public func isFinalAttempt(_ attempt: Int) -> Bool {
        return attempt >= maxRetries
    }

    /// Calculate the maximum total time all attempts could take
    /// Useful for setting overall operation timeouts
    public var maximumTotalTimeout: TimeInterval {
        guard !isUnlimited else { return .infinity }
        var total: TimeInterval = 0
        for attempt in 0..<maxRetries {
            total += timeout(forAttempt: attempt)
        }
        total += finalAttemptTimeout
        return total
    }
}

// MARK: - Retry State Tracking

/// Tracks the state of a retry sequence
public struct ATPRetryState: Sendable, Equatable {

    /// The retry policy being used
    public let policy: ATPRetryPolicy

    /// Current attempt number (0-based)
    public private(set) var currentAttempt: Int

    /// Whether all attempts have been exhausted
    public var isExhausted: Bool {
        return currentAttempt > policy.maxRetries
    }

    /// Whether this is the final attempt
    public var isFinalAttempt: Bool {
        return currentAttempt == policy.maxRetries
    }

    /// Timeout for the current attempt
    public var currentTimeout: TimeInterval {
        return policy.timeout(forAttempt: currentAttempt)
    }

    /// Number of attempts remaining (including current)
    public var attemptsRemaining: Int {
        return max(0, policy.totalAttempts - currentAttempt)
    }

    /// Create a new retry state
    public init(policy: ATPRetryPolicy = .default) {
        self.policy = policy
        self.currentAttempt = 0
    }

    /// Advance to the next attempt
    /// - Returns: true if there are more attempts available, false if exhausted
    @discardableResult
    public mutating func advance() -> Bool {
        currentAttempt += 1
        return !isExhausted
    }

    /// Reset to the initial state
    public mutating func reset() {
        currentAttempt = 0
    }
}

// MARK: - Retry Decision

/// Result of evaluating whether to retry
public enum ATPRetryDecision: Sendable, Equatable {
    /// Should retry with the specified timeout
    case retry(timeout: TimeInterval, attempt: Int, isFinal: Bool)

    /// All attempts exhausted, give up
    case giveUp(totalAttempts: Int)
}

extension ATPRetryState {

    /// Evaluate whether to retry after a timeout
    /// - Returns: Decision on whether to retry or give up
    public mutating func evaluateRetry() -> ATPRetryDecision {
        if isExhausted {
            return .giveUp(totalAttempts: currentAttempt)
        }

        let timeout = currentTimeout
        let isFinal = isFinalAttempt
        let attempt = currentAttempt

        advance()

        return .retry(timeout: timeout, attempt: attempt, isFinal: isFinal)
    }
}
