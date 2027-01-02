// P2PMessages.swift
// AppleTalkP2P
//
// What peers tell each other over the signaling relays: Directory cards, Trust Inbox messages and
// pairwise connection signals (docs/P2P_PROTOCOL.md section 3). Each is a small JSON payload in a
// signed message (`SignedMessage`), and all but the Directory card are encrypted to the recipient
// (`SealedMessage`). The browser build does this in `scripts/wasm/demo/p2p-crypto.mjs`.

#if !os(WASI)

import Crypto
public import Foundation
public import HybridCrypto

/// The purpose a message is signed and sealed for. A message made for one is refused as any other.
public enum P2PMessageLabel {
    public static let directory = "aftertalk.directory.v2"
    public static let inbox = "aftertalk.inbox.v2"
    public static let signal = "aftertalk.signal.v2"
}

/// Time limits of messages, which stop old ones from being replayed.
public enum P2PClock {
    /// How far a sender's clock may be off, in seconds. Also how long a message counts that relays
    /// do not store.
    public static let toleranceSeconds: Int64 = 300

    /// Whether a sender's `timestamp` is at most `maxAge` seconds old, and not from the future.
    /// Safe against overflow, because the timestamp comes from the network.
    public static func isAcceptable(
        _ timestamp: Int64, maxAge: Int64 = toleranceSeconds, now: Date = Date()
    ) -> Bool {
        let (age, overflow) = Int64(now.timeIntervalSince1970).subtractingReportingOverflow(timestamp)
        return !overflow && age >= -toleranceSeconds && age <= maxAge
    }
}

// MARK: - Key Cards

/// When a node publishes its own keys: whenever a relay may not have them, so after a connection, and
/// now and then because relays forget (`docs/P2P_PROTOCOL.md` §3.2.1).
public struct KeyCardSchedule: Sendable {
    private static let interval: Duration = .seconds(3600)

    private var relayCount = 0
    private var lastPublishedAt: ContinuousClock.Instant?

    public init() {}

    /// Call it when the relays in use change: a new one may not have the keys, however many there are.
    public mutating func relaysChanged() {
        relayCount = 0
    }

    /// Whether to publish now. Call it regularly, and publish if it says so.
    public mutating func isDue(connectedRelays: Int) -> Bool {
        let hasNewRelay = connectedRelays > relayCount
        relayCount = connectedRelays
        let now = ContinuousClock.now
        let isOld = lastPublishedAt.map { now - $0 >= Self.interval } ?? true
        guard connectedRelays > 0, hasNewRelay || isOld else { return false }
        lastPublishedAt = now
        return true
    }
}

extension SignalingTransport {
    /// Publishes a node's keys, encrypted under its ID.
    public func publishKeyCard(of identity: NodeIdentity) async throws {
        try await publishReplacing(
            topicTag: TrysteroTopics.keyCardTag(for: identity.peerID),
            content: KeyCard.seal(identity.keys.publicKeys),
            nostrSecret: NodeKeys.deriveSecret("nostr-key-card", from: identity.seed)
        )
    }
}

// MARK: - Text from strangers

/// Limits for the texts in cards and Trust Inbox messages. They hold for what peers send as well:
/// every node keeps hundreds of cards, so one without limits would take a lot of memory.
private enum P2PTextLimit {
    static let displayName = 48, zoneName = 32, cardNote = 96, inboxNote = 140, keyword = 32
    /// Most service names in a card.
    static let services = 32
    /// An invite token is 32 hexadecimal digits or less today.
    static let inviteToken = 256

    /// The first `count` characters. One character can hold any number of combining marks, so the
    /// bytes are limited too; an emoji of several parts takes up to about 35.
    static func cut(_ text: String, to count: Int) -> String {
        let characters = text.prefix(count)
        let maximumBytes = count * 40
        guard characters.utf8.count > maximumBytes else { return String(characters) }
        var bytes = 0
        return String(String.UnicodeScalarView(characters.unicodeScalars.prefix { scalar in
            bytes += UTF8.width(scalar)
            return bytes <= maximumBytes
        }))
    }
}

// MARK: - Directory

/// Public presence card (`docs/P2P_PROTOCOL.md` §3.3). It never holds an IP address or SDP, and it
/// comes with its sender's keys.
///
/// Every protocol version keeps ``version`` and ``timestamp``. Peers on another version are listed
/// too, so that the user can be told why they cannot be reached.
public struct DirectoryCard: Codable, Equatable, Sendable {
    /// The sender's ``P2PProtocol/version``.
    public let version: Int
    public let displayName: String
    public let zoneName: String
    public let note: String
    /// `"approval"` or `"public"`.
    public let accessMode: String
    public let services: [String]
    public let timestamp: Int64

    public init(
        displayName: String, zoneName: String, note: String, accessMode: String, services: [String],
        version: Int = P2PProtocol.version, now: Date = Date()
    ) {
        self.version = version
        self.displayName = P2PTextLimit.cut(displayName, to: P2PTextLimit.displayName)
        self.zoneName = P2PTextLimit.cut(zoneName, to: P2PTextLimit.zoneName)
        self.note = P2PTextLimit.cut(note, to: P2PTextLimit.cardNote)
        self.accessMode = accessMode
        self.services = services
        timestamp = Int64(now.timeIntervalSince1970)
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        timestamp = try fields.decode(Int64.self, forKey: .timestamp)
        // Another version may have changed these.
        displayName = P2PTextLimit.cut((try? fields.decode(String.self, forKey: .displayName)) ?? "", to: P2PTextLimit.displayName)
        zoneName = P2PTextLimit.cut((try? fields.decode(String.self, forKey: .zoneName)) ?? "", to: P2PTextLimit.zoneName)
        note = P2PTextLimit.cut((try? fields.decode(String.self, forKey: .note)) ?? "", to: P2PTextLimit.cardNote)
        accessMode = P2PTextLimit.cut((try? fields.decode(String.self, forKey: .accessMode)) ?? "approval", to: P2PTextLimit.keyword)
        services = ((try? fields.decode([String].self, forKey: .services)) ?? []).prefix(P2PTextLimit.services)
            .map { P2PTextLimit.cut($0, to: P2PTextLimit.keyword) }
    }

    /// The content of the relay event that announces this card.
    public func content(signedBy identity: NodeIdentity, powDifficulty: Int = 12) throws -> String {
        try SignedMessage.sign(
            JSONEncoder().encode(self), label: P2PMessageLabel.directory, sender: identity.keys,
            includesKeys: true, powDifficulty: powDifficulty
        ).frame.base64EncodedString()
    }

    /// Reads a card and checks its proof of work, signature and age. Accepts every protocol version.
    public static func open(
        _ content: String, minPowDifficulty: Int = 0, now: Date = Date()
    ) -> (card: DirectoryCard, sender: NodePublicKeys)? {
        guard let frame = Data(base64Encoded: content),
              let verified = SignedMessage(frame)?.verify(
                  label: P2PMessageLabel.directory, minPowDifficulty: minPowDifficulty
              ),
              let card = try? JSONDecoder().decode(Self.self, from: verified.payload),
              P2PProtocol.isReadable(version: card.version), P2PClock.isAcceptable(card.timestamp, now: now) else {
            return nil
        }
        return (card, verified.senderKeys)
    }

    public func directoryPeerCard(of sender: NodePublicKeys, seenAt: Date = Date()) -> DirectoryPeerCard {
        DirectoryPeerCard(
            peerID: sender.peerID, displayName: displayName, zoneName: zoneName, note: note,
            accessMode: accessMode, services: services, protocolVersion: version, seenAt: seenAt
        )
    }
}

// MARK: - Trust Inbox

/// A Trust Inbox message (`docs/P2P_PROTOCOL.md` §3.4), sealed to its recipient and with its
/// sender's keys.
///
/// The signature names the recipient, so whoever receives a message cannot seal it again to somebody
/// else, who would take it as sent to them by the original author. Every protocol version keeps
/// ``version``, ``kind`` and ``timestamp``.
public struct InboxMessage: Codable, Equatable, Sendable {
    /// How long relays keep Trust Requests and replies for a peer that is offline.
    public static let retentionSeconds: Int64 = 7 * 24 * 3600
    /// The kind that tells the sender of a message in another protocol version why nothing happens
    /// (§3.4.1). It is never answered.
    public static let versionNotice = "unsupported_version"

    /// The sender's ``P2PProtocol/version``.
    public let version: Int
    /// A ``TrustInboxKind`` or ``versionNotice``.
    public let kind: String
    public let displayName: String
    public let zoneName: String
    public let note: String
    public let inviteToken: String?
    /// Set when the sender picked the recipient from the public Directory. It is the sender's own
    /// statement: a modified client can leave it out.
    public let viaDirectory: Bool
    public let timestamp: Int64

    public init(
        kind: String, displayName: String = "", zoneName: String = "", note: String = "",
        inviteToken: String? = nil, viaDirectory: Bool = false,
        version: Int = P2PProtocol.version, now: Date = Date()
    ) {
        self.version = version
        self.kind = kind
        self.displayName = P2PTextLimit.cut(displayName, to: P2PTextLimit.displayName)
        self.zoneName = P2PTextLimit.cut(zoneName, to: P2PTextLimit.zoneName)
        self.note = P2PTextLimit.cut(note, to: P2PTextLimit.inboxNote)
        self.inviteToken = inviteToken
        self.viaDirectory = viaDirectory
        timestamp = Int64(now.timeIntervalSince1970)
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        kind = P2PTextLimit.cut(try fields.decode(String.self, forKey: .kind), to: P2PTextLimit.keyword)
        timestamp = try fields.decode(Int64.self, forKey: .timestamp)
        displayName = P2PTextLimit.cut((try? fields.decode(String.self, forKey: .displayName)) ?? "", to: P2PTextLimit.displayName)
        zoneName = P2PTextLimit.cut((try? fields.decode(String.self, forKey: .zoneName)) ?? "", to: P2PTextLimit.zoneName)
        note = P2PTextLimit.cut((try? fields.decode(String.self, forKey: .note)) ?? "", to: P2PTextLimit.inboxNote)
        inviteToken = (try? fields.decode(String.self, forKey: .inviteToken))
            .flatMap { $0.utf8.count <= P2PTextLimit.inviteToken ? $0 : nil }
        viaDirectory = (try? fields.decode(Bool.self, forKey: .viaDirectory)) ?? false
    }

    /// Whether a stranger can send this kind unasked. It then has to carry proof of work. An invite
    /// token does not replace it: only the recipient can tell whether a token is valid.
    var requiresProofOfWork: Bool {
        ![TrustInboxKind.trustAccepted.rawValue, TrustInboxKind.trustRevoked.rawValue, Self.versionNotice]
            .contains(kind)
    }

    /// Whether relays keep the message for a recipient that is offline. A hello is for now only, and
    /// a version notice could be read after the peer was updated.
    public var isStored: Bool {
        kind != TrustInboxKind.publicHello.rawValue && kind != Self.versionNotice
    }

    public func isFresh(now: Date = Date()) -> Bool {
        P2PClock.isAcceptable(timestamp, now: now)
    }

    /// The content of the relay event that carries this message to `recipient`.
    public func content(
        from identity: NodeIdentity, to recipient: NodePublicKeys, powDifficulty: Int = 12
    ) throws -> String {
        let frame = try SignedMessage.sign(
            JSONEncoder().encode(self), label: P2PMessageLabel.inbox, sender: identity.keys,
            recipientID: recipient.id, includesKeys: true, powDifficulty: requiresProofOfWork ? powDifficulty : 0
        ).frame
        return try SealedMessage.seal(frame, label: P2PMessageLabel.inbox, to: recipient).base64EncodedString()
    }

    /// Opens a message to `recipient` and checks its proof of work, signature and age. Accepts
    /// every protocol version. The digest names the message.
    public static func open(
        _ content: String, recipient: NodeIdentity, minPowDifficulty: Int = 0, now: Date = Date()
    ) -> (message: InboxMessage, sender: NodePublicKeys, digest: Data)? {
        guard let sealed = Data(base64Encoded: content),
              let frame = SealedMessage.open(sealed, label: P2PMessageLabel.inbox, recipient: recipient.keys),
              let signed = SignedMessage(frame),
              // Not trusted yet, but it says how much work the message must show.
              let message = try? JSONDecoder().decode(Self.self, from: signed.payload),
              let verified = signed.verify(
                  label: P2PMessageLabel.inbox, recipientID: recipient.keys.publicKeys.id,
                  minPowDifficulty: message.requiresProofOfWork ? minPowDifficulty : 0
              ),
              P2PProtocol.isReadable(version: message.version),
              P2PClock.isAcceptable(
                  message.timestamp,
                  maxAge: message.isStored ? retentionSeconds : P2PClock.toleranceSeconds, now: now
              ) else { return nil }
        return (message, verified.senderKeys, Data(SHA256.hash(data: verified.signedBytes)))
    }
}

// MARK: - Pairwise Signals

/// A WebRTC offer or answer, or a goodbye, between two peers that know each other's keys
/// (`docs/P2P_PROTOCOL.md` §3.5).
///
/// Offer and answer also agree on the keys of the connection's own encryption (§4.4): the offer
/// brings a one-time X-Wing public key, the answer a ciphertext for it.
public struct PairwiseSignal: Codable, Equatable, Sendable {
    /// What the signal is for.
    public enum Kind: String, Codable, Sendable {
        case offer, answer, bye
    }

    /// The sender's ``P2PProtocol/version``. Trusted peers connect without an inbox message, so
    /// this is where they notice a difference.
    public let version: Int
    public let kind: Kind
    public let sessionNonce: String
    /// WebRTC session description (RFC 8866, RFC 8841). Absent between in-memory test peers.
    public let sdp: String?
    /// Offer: one-time X-Wing public key. Answer: X-Wing ciphertext for the key of the offer.
    public let keyExchange: Data?
    /// Answer: SHA-256 of the signed bytes of the offer it belongs to.
    public let offerHash: Data?
    public let timestamp: Int64

    public init(
        kind: Kind, sessionNonce: String, sdp: String? = nil, keyExchange: Data? = nil, offerHash: Data? = nil,
        version: Int = P2PProtocol.version, now: Date = Date()
    ) {
        self.version = version
        self.kind = kind
        self.sessionNonce = sessionNonce
        self.sdp = sdp
        self.keyExchange = keyExchange
        self.offerHash = offerHash
        timestamp = Int64(now.timeIntervalSince1970)
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        timestamp = try fields.decode(Int64.self, forKey: .timestamp)
        guard version == P2PProtocol.version else {
            // The rest may have changed. Nobody goes further with it than the version.
            (kind, sessionNonce, sdp, keyExchange, offerHash) = (.bye, "", nil, nil, nil)
            return
        }
        kind = try fields.decode(Kind.self, forKey: .kind)
        sessionNonce = try fields.decode(String.self, forKey: .sessionNonce)
        sdp = try fields.decodeIfPresent(String.self, forKey: .sdp)
        keyExchange = try fields.decodeIfPresent(Data.self, forKey: .keyExchange)
        offerHash = try fields.decodeIfPresent(Data.self, forKey: .offerHash)
    }

    /// A signed signal, not sealed yet.
    public struct Signed: Sendable {
        let frame: Data
        /// SHA-256 of the signed bytes.
        public let hash: Data

        /// The content of a relay event that carries the signal. An offer may be sent more than once.
        public func content(to recipient: NodePublicKeys) throws -> String {
            try SealedMessage.seal(frame, label: P2PMessageLabel.signal, to: recipient).base64EncodedString()
        }
    }

    public func signed(by identity: NodeIdentity, to recipient: NodePublicKeys) throws -> Signed {
        let (frame, signedBytes) = try SignedMessage.sign(
            JSONEncoder().encode(self), label: P2PMessageLabel.signal, sender: identity.keys, recipientID: recipient.id
        )
        return Signed(frame: frame, hash: Data(SHA256.hash(data: signedBytes)))
    }

    /// Opens a signal from `sender` and checks its signature and age. Accepts every protocol
    /// version. The hash is that of the signed bytes.
    public static func open(
        _ content: String, recipient: NodeIdentity, sender: NodePublicKeys, now: Date = Date()
    ) -> (signal: PairwiseSignal, hash: Data)? {
        guard let sealed = Data(base64Encoded: content),
              let frame = SealedMessage.open(sealed, label: P2PMessageLabel.signal, recipient: recipient.keys),
              let verified = SignedMessage(frame)?.verify(
                  label: P2PMessageLabel.signal, recipientID: recipient.keys.publicKeys.id, senderKeys: sender
              ),
              let signal = try? JSONDecoder().decode(Self.self, from: verified.payload),
              P2PProtocol.isReadable(version: signal.version),
              P2PClock.isAcceptable(signal.timestamp, now: now) else { return nil }
        return (signal, Data(SHA256.hash(data: verified.signedBytes)))
    }
}

/// The key agreement of a connection between peers (`docs/P2P_PROTOCOL.md` §4.4).
///
/// Both signatures cover their side of it, and the secrets depend on both signed messages. Each
/// connection uses a new key pair, so its traffic stays secret even if the peers' seeds leak later.
public enum P2PKeyAgreement {
    /// The secrets of the connection that `offerHash` and `answerHash` made.
    static func secrets(sharedSecret: SymmetricKey, offerHash: Data, answerHash: Data) -> SessionSecrets {
        SessionSecrets(
            sharedSecret: sharedSecret,
            transcriptHash: Data(SHA256.hash(data: Data("aftertalk.p2p-session.v1".utf8) + offerHash + answerHash))
        )
    }
}

#endif
