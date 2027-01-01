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

/// A manual WebRTC offer or answer code of the Web Demo (`docs/P2P_PROTOCOL.md` §3.0): a prefix,
/// then JSON in unpadded base64url (RFC 4648 §5). `p2p-bridge.mjs` makes and reads these codes. Swift
/// checks only the version and that a message is there, so that the Add Peer dialog can refuse a code
/// before it saves a request.
struct P2PManualPairingCode {
    private struct Fields: Decodable {
        /// Codes from before version 3 have none.
        let version: Int?
        let peerId: String
        /// The signed offer or answer in Base64. Codes from before version 4 have none.
        let message: String?
    }

    private let body: Substring

    /// - Returns: nil if `text` is not a pairing code but, for example, a peer code.
    init?(_ text: String) {
        guard let prefix = ["aftertalk-offer:", "aftertalk-answer:"].first(where: text.hasPrefix) else { return nil }
        body = text.dropFirst(prefix.count)
    }

    /// Throws if the code cannot be read or has another protocol version.
    /// - Returns: Who made the code.
    @discardableResult
    func checkVersion() throws -> String {
        var base64 = String(body.map { $0 == "-" ? "+" : $0 == "_" ? "/" : $0 })
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let json = Data(base64Encoded: base64),
              let fields = try? JSONDecoder().decode(Fields.self, from: json) else {
            throw P2PIdentityError.unreadablePairingCode
        }
        if let problem = P2PVersionProblem(peerVersion: fields.version ?? 1) {
            throw P2PIdentityError.incompatibleVersion(problem)
        }
        guard let message = fields.message.flatMap({ Data(base64Encoded: $0) }), !message.isEmpty else {
            throw P2PIdentityError.unreadablePairingCode
        }
        return fields.peerId.lowercased()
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
