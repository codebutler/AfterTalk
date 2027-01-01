// StandaloneMCPBackend+IdleSessions.swift
// AfterTalkMCP
//
// Closes connections to Macs that an assistant has left open.

#if !os(WASI)
import Foundation
import Logging

extension StandaloneMCPBackend {

    /// Starts to look for forgotten sessions, unless that runs already. It ends with the last session.
    ///
    /// An assistant can quit or lose the ID of a session at any time. A Network Assistant session would
    /// then keep the Mac under control, and a Mac has only a few places for such sessions.
    func closeIdleSessionsLater() {
        guard idleSessionTask == nil else { return }
        let pause = Duration.seconds(min(30, configuration.sessionIdleTimeoutSeconds / 4))
        idleSessionTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled, let self, await self.keepsWatchingSessions() else { return }
            }
        }
    }

    private func keepsWatchingSessions() async -> Bool {
        await closeIdleSessions()
        guard sessions.isEmpty, anaSessions.isEmpty else { return true }
        idleSessionTask = nil
        return false
    }

    /// Closes the sessions that were last used longer ago than the configured time.
    func closeIdleSessions(now: Date = Date()) async {
        let limit = configuration.sessionIdleTimeoutSeconds
        func isOld(_ lastUsed: Date?) -> Bool { lastUsed.map { now.timeIntervalSince($0) >= limit } ?? false }

        for (id, session) in sessions where isOld(session.lastUsed) {
            // A long transfer counts as use until it ends. The session may be used again meanwhile.
            guard await coordinator.isIdle(id, for: .seconds(limit)), isOld(sessions[id]?.lastUsed) else { continue }
            logger.info("Closing AFP session \(id), which was not used for \(Int(limit)) seconds")
            _ = try? await disconnectAFP(sessionID: id)
        }
        for (id, session) in anaSessions where isOld(session.lastUsed) {
            guard await coordinator.isIdle("ana:\(session.target)", for: .seconds(limit)),
                  isOld(anaSessions[id]?.lastUsed) else { continue }
            logger.info("Closing Network Assistant session \(id), which was not used for \(Int(limit)) seconds")
            _ = await closeANASession(id: id)
        }
    }
}
#endif
