#if !os(WASI)
public import Foundation
#else
import Foundation
#endif

// MARK: - P2P Protocol Version (`docs/P2P_PROTOCOL.md` §3.0)

/// The one version number of the AfterTalk P2P protocol. Peers work together only if theirs are
/// equal; there is no negotiation and no older format is spoken.
///
/// Raise ``version`` with every change that a peer on the previous one could misread: signaling
/// payloads, topic names, key derivation, or DataChannel framing. Never change the parts that
/// tell the versions apart (§3.0 "Frozen formats"): the Directory card, the envelope of a sealed
/// inbox message, and ``P2PVersionNotice``.
public enum P2PProtocol {
    /// Written in every signaling payload. The Directory card said 1 and the inbox message 2
    /// before they shared a number, so it starts above both.
    public static let version = 3
    /// Older peers do not know ``P2PVersionNotice``, so they are not sent one.
    static let firstVersionWithNotices = 3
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
/// reads only the version, so that the Add Peer dialog can refuse a code before it saves a request.
struct P2PManualPairingCode {
    private struct Fields: Decodable {
        /// Codes from before version 3 have none.
        let version: Int?
        let peerId: String
        let sdp: String
    }

    private let body: Substring

    /// - Returns: nil if `text` is not a pairing code but, for example, a peer code.
    init?(_ text: String) {
        guard let prefix = ["aftertalk-offer:", "aftertalk-answer:"].first(where: text.hasPrefix) else { return nil }
        body = text.dropFirst(prefix.count)
    }

    /// Throws if the code cannot be read or has another protocol version.
    func checkVersion() throws {
        var base64 = String(body.map { $0 == "-" ? "+" : $0 == "_" ? "/" : $0 })
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let json = Data(base64Encoded: base64),
              let fields = try? JSONDecoder().decode(Fields.self, from: json) else {
            throw P2PIdentityError.unreadablePairingCode
        }
        if let problem = P2PVersionProblem(peerVersion: fields.version ?? 1) {
            throw P2PIdentityError.incompatibleVersion(problem)
        }
    }
}

#if !os(WASI)
// The browser build does this in `p2p-crypto.mjs`.

/// The reply to a message in another protocol version (§3.4.1), so that its sender learns why
/// nothing happens. Its format is the same in every version.
///
/// It is signed, because the sender acts on it, and sealed like any inbox message. It is
/// ephemeral: one that a relay kept could be read after the peer had been updated.
public struct P2PVersionNotice: Codable, Equatable, Sendable {
    /// Reserved in ``P2PInboxEnvelope/kind``. A notice is never answered with a notice.
    public static let kind = "unsupported_version"
    /// Accepted age, in either direction.
    static let maxAgeSeconds: Int64 = 300

    public let kind: String
    /// The protocol version of the peer that sends the notice.
    public let version: Int
    public let fromPeerID: String
    public let toPeerID: String
    public let timestamp: Int64
    public let signatureHex: String

    public init(
        identity: NodeIdentity,
        recipientPeerID: String,
        version: Int = P2PProtocol.version,
        now: Date = Date()
    ) throws {
        self.kind = Self.kind
        self.version = version
        self.fromPeerID = identity.peerID
        self.toPeerID = recipientPeerID.lowercased()
        self.timestamp = Int64(now.timeIntervalSince1970)
        self.signatureHex = try identity.sign(Self.canonicalBytes(
            version: version, fromPeerID: identity.peerID, toPeerID: self.toPeerID, timestamp: self.timestamp
        )).p2pHexString
    }

    /// Checks recipient, age and signature.
    public func verify(recipientPeerID: String, now: Date = Date()) -> Bool {
        guard kind == Self.kind, version > 0, toPeerID == recipientPeerID.lowercased(),
              let pub = Data(canonicalPeerID: fromPeerID),
              let sig = Data(p2pHexString: signatureHex), sig.count == 64 else { return false }
        // Overflow-safe: `timestamp` comes from the network.
        let (age, overflow) = Int64(now.timeIntervalSince1970).subtractingReportingOverflow(timestamp)
        guard !overflow, age >= -Self.maxAgeSeconds, age <= Self.maxAgeSeconds else { return false }
        let signed = Self.canonicalBytes(
            version: version, fromPeerID: fromPeerID, toPeerID: toPeerID, timestamp: timestamp
        )
        return NodeIdentity.verify(signature: sig, for: signed, publicKey: pub)
    }

    /// The signed bytes, in the length-prefixed form of `SignedInboxMessage` (§3.4).
    private static func canonicalBytes(version: Int, fromPeerID: String, toPeerID: String, timestamp: Int64) -> Data {
        let fields = ["aftertalk.version", "\(version)", fromPeerID, toPeerID, "\(timestamp)"]
        return Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8)
    }
}

/// The fields of a sealed inbox message that every protocol version keeps (§3.0): enough to
/// recognise a message in another version and to answer it. Nothing here is authenticated.
struct P2PInboxEnvelope: Decodable {
    let version: Int
    let kind: String
    let fromPeerID: String
    /// Absent from a ``P2PVersionNotice``.
    let fromEncryptionPublicKeyHex: String?
}
#endif

/// Bounds how many notices a node sends. The request that triggers one is unauthenticated, so
/// anybody could otherwise have this node publish without end, or to a third peer.
struct P2PVersionNoticeLimiter {
    static let perPeerInterval: Duration = .seconds(10)
    static let window: Duration = .seconds(60)
    static let maxPerWindow = 20

    /// Bounded: entries older than `window` go away on each call, and `maxPerWindow` caps the rest.
    private var sent: [(peerID: String, at: ContinuousClock.Instant)] = []

    /// - Returns: whether a notice may go to `peerID` now, and if so counts it as sent.
    mutating func allows(peerID: String, peerVersion: Int, now: ContinuousClock.Instant = .now) -> Bool {
        guard peerVersion >= P2PProtocol.firstVersionWithNotices, peerVersion != P2PProtocol.version else { return false }
        sent.removeAll { now - $0.at >= Self.window }
        guard sent.count < Self.maxPerWindow,
              !sent.contains(where: { $0.peerID == peerID && now - $0.at < Self.perPeerInterval }) else { return false }
        sent.append((peerID, now))
        return true
    }
}

/// Which known peers turned out to be on another protocol version, from signed or pairwise
/// encrypted evidence only.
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
