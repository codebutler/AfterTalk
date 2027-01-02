import Foundation

// MARK: - P2P Protocol Version (`docs/P2P_PROTOCOL.md` §3.0)

/// The one version number of the AfterTalk P2P protocol. Peers work together only if theirs are
/// equal; there is no negotiation and no older format is spoken.
///
/// Raise ``version`` with every change that a peer on the previous one could misread: signaling
/// payloads, key agreement, or DataChannel framing. Never change the parts that tell the versions
/// apart (§3.0 "Frozen formats"): topics, signed and sealed messages with their labels, and the
/// `version`, `kind` and `timestamp` of their payloads.
public enum P2PProtocol {
    /// Written in every signaling payload. Versions below 4 used other keys, formats and topics, so
    /// their peers are never heard of.
    public static let version = 4

    /// The highest version number of a message that is read. The browser build's `Int` has 32 bits.
    static let maxVersion = 65535

    /// Whether a message with this version number is read at all, also if it is another version's.
    static func isReadable(version: Int) -> Bool { (1...maxVersion).contains(version) }
}

/// Why a peer on another protocol version cannot be reached, in words for the user.
public enum P2PVersionProblem: Equatable, Sendable {
    case peerIsOutdated
    case thisSideIsOutdated

    /// - Returns: nil if `peerVersion` is this side's own.
    public init?(peerVersion: Int) {
        if peerVersion == P2PProtocol.version { return nil }
        self = peerVersion < P2PProtocol.version ? .peerIsOutdated : .thisSideIsOutdated
    }

    public var message: String {
        switch self {
        case .peerIsOutdated:
            return "This peer is using an older version of AfterTalk and needs to update."
        case .thisSideIsOutdated:
            #if os(WASI)
            return "Your AfterTalk is out of date. Reload the page to connect."
            #else
            return "Your AfterTalk is out of date. Update it to connect."
            #endif
        }
    }
}

/// Bounds how many version notices a node sends, because anybody can ask for one.
struct P2PVersionNoticeLimiter {
    static let perPeerInterval: Duration = .seconds(10)
    static let window: Duration = .seconds(60)
    static let maxPerWindow = 20

    /// Bounded: entries older than `window` go away on each call, and `maxPerWindow` caps the rest.
    private var sent: [(peerID: String, at: ContinuousClock.Instant)] = []

    /// - Returns: whether a notice may go to `peerID` now, and if so counts it as sent.
    mutating func allows(peerID: String, peerVersion: Int, now: ContinuousClock.Instant = .now) -> Bool {
        guard peerVersion != P2PProtocol.version else { return false }
        sent.removeAll { now - $0.at >= Self.window }
        guard sent.count < Self.maxPerWindow,
              !sent.contains(where: { $0.peerID == peerID && now - $0.at < Self.perPeerInterval }) else { return false }
        sent.append((peerID, now))
        return true
    }
}

/// Which known peers turned out to be on another protocol version, from signed messages only.
struct P2PVersionTracker {
    private(set) var problems: [String: P2PVersionProblem] = [:]

    /// Records the version a peer proved to have.
    /// - Returns: the problem if the user has not been told about it yet.
    mutating func record(version: Int, peerID: String) -> P2PVersionProblem? {
        let problem = P2PVersionProblem(peerVersion: version)
        guard problems[peerID] != problem else { return nil }
        problems[peerID] = problem
        return problem
    }

    /// Forgets a peer, so that the next attempt to reach it reports a problem again.
    mutating func forget(peerID: String) {
        problems.removeValue(forKey: peerID)
    }
}
