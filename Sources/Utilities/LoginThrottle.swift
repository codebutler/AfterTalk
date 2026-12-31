// LoginThrottle.swift
// Utilities
//
// Limits password guessing, for the servers that people log in to.

/// Failed logins per client, shared by every session of a server: a client that keeps guessing passwords is
/// locked out for a while, and others are not affected.
///
/// The caller chooses the key, such as an IP address without its port, so that a new connection does not
/// start the count again.
public final class LoginThrottle: @unchecked Sendable {
    public static let maxFailuresPerClient = 10
    public static let window: Duration = .seconds(300)
    private let lock = PlatformLock()
    private var failures: [String: (count: Int, since: ContinuousClock.Instant)] = [:]

    public init() {}

    public func isLockedOut(_ clientKey: String) -> Bool {
        lock.withLock {
            guard let entry = failures[clientKey] else { return false }
            if ContinuousClock.now - entry.since > Self.window {
                failures[clientKey] = nil
                return false
            }
            return entry.count >= Self.maxFailuresPerClient
        }
    }

    public func failed(_ clientKey: String) {
        lock.withLock {
            if let entry = failures[clientKey], ContinuousClock.now - entry.since <= Self.window {
                failures[clientKey] = (entry.count + 1, entry.since)
            } else {
                if failures.count >= 4096 { failures.removeAll() }
                failures[clientKey] = (1, .now)
            }
        }
    }
}
