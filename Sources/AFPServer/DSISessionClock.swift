// DSISessionClock.swift
// AFPServer
//
// When a DSI server sends a tickle and when it gives a client up, shared by the SwiftNIO server and
// the browser's virtual TCP server.

/// How long a DSI client has been silent, and what the server does about it at each tickle interval.
///
/// Both ends of a DSI session send `DSITickle` every 30 seconds while they have nothing else to say, and a
/// server that has heard nothing for two minutes ends the session (*Apple Filing Protocol Programming
/// Guide*, "DSITickle"; the same times as ASP, *Inside AppleTalk, 2nd Ed.*, Ch. 11, p. 11-20).
public struct DSISessionClock: Sendable {
    /// What the server does at a tickle interval.
    public enum Action: Equatable, Sendable {
        /// The client sleeps (`FPZzzzz`): say nothing and wait.
        case wait
        case sendTickle
        /// The client was open for ``loginLimit`` without a login.
        case closeNeverLoggedIn
        case closeSilent
    }

    /// Time from `DSIOpenSession` to a login, so that visitors who never log in don't use up the sessions.
    static let loginLimit: Duration = .seconds(600)

    public var isLoggedIn = false
    private let openedAt: ContinuousClock.Instant
    private var lastActivity: ContinuousClock.Instant
    /// Until when the client may stay silent after `FPZzzzz` (`0x7A`).
    private var sleepsUntil: ContinuousClock.Instant?

    public init(now: ContinuousClock.Instant = .now) {
        openedAt = now
        lastActivity = now
    }

    /// Something arrived from the client. A tickle does not end its sleep, a command does.
    public mutating func noteActivity(isCommand: Bool = false, now: ContinuousClock.Instant = .now) {
        lastActivity = now
        if isCommand { sleepsUntil = nil }
    }

    /// Starts AFP 3.2 `FPZzzzz` sleep mode, or ends it with `nil`.
    public mutating func setSleep(_ duration: Duration?, now: ContinuousClock.Instant = .now) {
        lastActivity = now
        sleepsUntil = duration.map { now + $0 }
    }

    /// What to do now. Called once per tickle interval.
    public mutating func nextAction(timing: ASPServerTiming, now: ContinuousClock.Instant = .now) -> Action {
        if let end = sleepsUntil {
            if now < end { return .wait }
            // The sleep is over, and the silence counts from here, or from what came after it.
            sleepsUntil = nil
            lastActivity = max(lastActivity, end)
        }
        if !isLoggedIn, now - openedAt > Self.loginLimit { return .closeNeverLoggedIn }
        return now - lastActivity >= timing.maintenanceTimeout ? .closeSilent : .sendTickle
    }
}
