// TrysteroSignaling.swift
// AppleTalkP2P
//
// Serverless Trystero-compatible Nostr signaling layer:
// - Public Directory Presence (`aftertalk.directory.v1`, signed Ed25519 + NIP-13 PoW, zero IP/SDP)
// - X25519-sealed Trust Inbox (`trust_request`, `trust_accepted`, `trust_revoked`, `public_hello`)
// - Pairwise ECDH-encrypted WebRTC/UDP matchmaking (`SHA-256("aftertalk.pair.v1:" + sortedPubs)`)
// - Real `NostrRelayPool` (SwiftNIO WebSocket + TLS `wss://`, BIP-340 NIP-01 event signing)
// - Deterministic `InMemorySignalingHub` for zero-network unit & E2E tests

#if !os(WASI)

public import Foundation
public import Crypto
import Logging
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOWebSocket
import NIOSSL

private let sigLogger = Logger(label: "com.codebutler.aftertalk.p2p.signaling")

// MARK: - Trystero Topic Derivation

extension TrysteroTopics {
    /// SHA-256 hex topic tag matching Trystero's topic isolation convention.
    public static func topicHash(_ seed: String) -> String {
        Data(SHA256.hash(data: Data(seed.utf8))).p2pHexString
    }

    public static var directoryTopicHash: String {
        topicHash(directoryTopicSeed)
    }

    /// Deterministic pairwise topic tag shared only between `peerA` and `peerB`.
    public static func pairwiseTopicHash(_ peerA: String, _ peerB: String) -> String {
        let a = peerA.lowercased()
        let b = peerB.lowercased()
        let (lo, hi) = a <= b ? (a, b) : (b, a)
        return topicHash("aftertalk.pair.v1:\(lo):\(hi)")
    }

    /// Inbox tag derived from recipient's Ed25519 peerID (hex).
    public static func inboxTag(for peerID: String) -> String {
        topicHash("aftertalk.inbox.v1:\(peerID.lowercased())")
    }
}

// MARK: - Signed Signaling Payloads

/// Public presence card published on the Directory topic (NEVER contains IP addresses or SDP).
///
/// Its fields and signed bytes are frozen (`docs/P2P_PROTOCOL.md` §3.0, §3.3): peers on another
/// protocol version are listed too, so that the user can be told why they cannot be reached.
public struct SignedDirectoryCard: Codable, Equatable, Sendable {
    /// The sender's ``P2PProtocol/version``.
    public let version: Int
    public let peerID: String
    public let encryptionPublicKeyHex: String
    public let displayName: String
    public let zoneName: String
    public let note: String
    public let accessMode: String // "approval" | "public"
    public let services: [String]
    public let timestamp: Int64
    public let powNonce: UInt64
    public let signatureHex: String

    public init(
        identity: NodeIdentity,
        displayName: String,
        zoneName: String,
        note: String,
        accessMode: String,
        services: [String],
        powDifficulty: Int = 12,
        version: Int = P2PProtocol.version,
        now: Date = Date()
    ) throws {
        self.version = version
        self.peerID = identity.peerID
        self.encryptionPublicKeyHex = identity.encryptionPublicKey.p2pHexString
        self.displayName = String(displayName.prefix(48))
        self.zoneName = String(zoneName.prefix(32))
        self.note = String(note.prefix(96))
        self.accessMode = accessMode
        self.services = services
        self.timestamp = Int64(now.timeIntervalSince1970)
        let canonical = Self.canonicalBytes(
            version: version, peerID: identity.peerID, encHex: self.encryptionPublicKeyHex,
            displayName: self.displayName, zoneName: self.zoneName, note: self.note,
            accessMode: accessMode, services: services, timestamp: self.timestamp
        )
        self.powNonce = NIP13PoW.mine(payload: canonical, difficulty: powDifficulty)
        var signedData = canonical
        signedData.append(contentsOf: ":\(self.powNonce)".utf8)
        self.signatureHex = try identity.sign(signedData).p2pHexString
    }

    /// Checks age, proof of work and signature. Accepts every protocol version.
    public func verify(minPowDifficulty: Int = 0, maxAgeSeconds: Int64 = 300, now: Date = Date()) -> Bool {
        guard version > 0,
              let pub = Data(canonicalPeerID: peerID),
              let enc = Data(p2pHexString: encryptionPublicKeyHex), enc.count == 32,
              let sig = Data(p2pHexString: signatureHex), sig.count == 64 else {
            return false
        }
        let nowSec = Int64(now.timeIntervalSince1970)
        // Use overflow-safe delta check so untrusted Nostr directory JSON timestamps (e.g. Int64.min)
        // never trap `nowSec - timestamp` or `abs(Int64.min)` before PoW/signature verification.
        let (delta, overflow) = nowSec.subtractingReportingOverflow(timestamp)
        if overflow || delta == Int64.min || abs(delta) > maxAgeSeconds { return false }
        let canonical = Self.canonicalBytes(
            version: version, peerID: peerID, encHex: encryptionPublicKeyHex,
            displayName: displayName, zoneName: zoneName, note: note,
            accessMode: accessMode, services: services, timestamp: timestamp
        )
        guard NIP13PoW.verify(payload: canonical, nonce: powNonce, difficulty: minPowDifficulty) else {
            return false
        }
        var signedData = canonical
        signedData.append(contentsOf: ":\(powNonce)".utf8)
        return NodeIdentity.verify(signature: sig, for: signedData, publicKey: pub)
    }

    public func toDirectoryPeerCard(seenAt: Date = Date()) -> DirectoryPeerCard {
        DirectoryPeerCard(
            peerID: peerID,
            encryptionPublicKeyHex: encryptionPublicKeyHex,
            displayName: displayName,
            zoneName: zoneName,
            note: note,
            accessMode: accessMode,
            services: services,
            protocolVersion: version,
            seenAt: seenAt
        )
    }

    private static func canonicalBytes(
        version: Int, peerID: String, encHex: String,
        displayName: String, zoneName: String, note: String,
        accessMode: String, services: [String], timestamp: Int64
    ) -> Data {
        let joined = [
            "dir", "\(version)", peerID.lowercased(), encHex.lowercased(),
            displayName, zoneName, note, accessMode, services.sorted().joined(separator: ","), "\(timestamp)"
        ].joined(separator: "|")
        return Data(joined.utf8)
    }
}

/// Encrypted Trust Inbox message types sealed with X25519 to the recipient's encryption key.
public enum TrustInboxKind: String, Codable, Sendable {
    case trustRequest = "trust_request"
    case trustAccepted = "trust_accepted"
    case trustRevoked = "trust_revoked"
    case publicHello = "public_hello"
}

/// A signed Trust Inbox message (`docs/P2P_PROTOCOL.md` §3.4).
///
/// It names the recipient, so that whoever receives a message cannot seal it again to somebody
/// else, who would take it as sent to them by the original author.
public struct SignedInboxMessage: Codable, Equatable, Sendable {
    /// How long relays keep Trust Requests and replies for a peer that is offline.
    public static let retentionSeconds: Int64 = 7 * 24 * 3600
    /// Accepted clock difference; also the lifetime of a `public_hello`, which is never stored.
    public static let clockToleranceSeconds: Int64 = 300

    /// The sender's ``P2PProtocol/version``. Only this side's own is accepted.
    public let version: Int
    public let kind: TrustInboxKind
    public let fromPeerID: String
    /// The peer this message is meant for.
    public let toPeerID: String
    public let fromEncryptionPublicKeyHex: String
    public let displayName: String
    public let zoneName: String
    public let note: String
    public let inviteToken: String?
    /// Set when the sender picked the recipient from the public Directory. It is the sender's
    /// own statement: a modified client can leave it out.
    public let viaDirectory: Bool?
    public let timestamp: Int64
    public let powNonce: UInt64
    public let signatureHex: String

    public init(
        kind: TrustInboxKind,
        identity: NodeIdentity,
        recipientPeerID: String,
        displayName: String,
        zoneName: String,
        note: String = "",
        inviteToken: String? = nil,
        viaDirectory: Bool = false,
        powDifficulty: Int = 12,
        now: Date = Date()
    ) throws {
        self.version = P2PProtocol.version
        self.kind = kind
        self.fromPeerID = identity.peerID
        self.toPeerID = recipientPeerID.lowercased()
        self.fromEncryptionPublicKeyHex = identity.encryptionPublicKey.p2pHexString
        self.displayName = String(displayName.prefix(48))
        self.zoneName = String(zoneName.prefix(32))
        self.note = String(note.prefix(140))
        self.inviteToken = inviteToken
        self.viaDirectory = viaDirectory ? true : nil
        self.timestamp = Int64(now.timeIntervalSince1970)
        let canonical = Self.canonicalBytes(
            kind: kind, fromPeerID: identity.peerID, toPeerID: self.toPeerID,
            encHex: self.fromEncryptionPublicKeyHex,
            displayName: self.displayName, zoneName: self.zoneName, note: self.note,
            inviteToken: inviteToken, viaDirectory: viaDirectory, timestamp: self.timestamp
        )
        self.powNonce = Self.requiresProofOfWork(kind)
            ? NIP13PoW.mine(payload: canonical, difficulty: powDifficulty)
            : 0
        var signedData = canonical
        signedData.append(contentsOf: ":\(self.powNonce)".utf8)
        self.signatureHex = try identity.sign(signedData).p2pHexString
    }

    /// Messages a stranger can send unasked carry NIP-13 work. An invite token does not replace
    /// it: only the recipient can tell whether a token is valid, so the sender always works.
    private static func requiresProofOfWork(_ kind: TrustInboxKind) -> Bool {
        kind == .trustRequest || kind == .publicHello
    }

    /// Checks recipient, age, proof of work and signature.
    public func verify(recipientPeerID: String, minRequestPowDifficulty: Int = 0, now: Date = Date()) -> Bool {
        guard version == P2PProtocol.version,
              toPeerID == recipientPeerID.lowercased(),
              let pub = Data(canonicalPeerID: fromPeerID),
              let enc = Data(p2pHexString: fromEncryptionPublicKeyHex), enc.count == 32,
              let sig = Data(p2pHexString: signatureHex), sig.count == 64 else {
            return false
        }
        // Overflow-safe age check: `timestamp` comes from the network.
        let (age, overflow) = Int64(now.timeIntervalSince1970).subtractingReportingOverflow(timestamp)
        let maxAge = kind == .publicHello ? Self.clockToleranceSeconds : Self.retentionSeconds
        guard !overflow, age >= -Self.clockToleranceSeconds, age <= maxAge else { return false }
        let canonical = Self.canonicalBytes(
            kind: kind, fromPeerID: fromPeerID, toPeerID: toPeerID, encHex: fromEncryptionPublicKeyHex,
            displayName: displayName, zoneName: zoneName, note: note,
            inviteToken: inviteToken, viaDirectory: viaDirectory == true, timestamp: timestamp
        )
        if Self.requiresProofOfWork(kind) && minRequestPowDifficulty > 0 {
            guard NIP13PoW.verify(payload: canonical, nonce: powNonce, difficulty: minRequestPowDifficulty) else {
                return false
            }
        }
        var signedData = canonical
        signedData.append(contentsOf: ":\(powNonce)".utf8)
        return NodeIdentity.verify(signature: sig, for: signedData, publicKey: pub)
    }

    /// The signed bytes: every field as `<UTF-8 length in decimal>:<bytes>`, so no field can
    /// run into the next one whatever it contains.
    private static func canonicalBytes(
        kind: TrustInboxKind, fromPeerID: String, toPeerID: String, encHex: String,
        displayName: String, zoneName: String, note: String,
        inviteToken: String?, viaDirectory: Bool, timestamp: Int64
    ) -> Data {
        let fields = [
            "aftertalk.inbox", "\(P2PProtocol.version)", kind.rawValue,
            fromPeerID.lowercased(), toPeerID.lowercased(), encHex.lowercased(),
            displayName, zoneName, note, inviteToken ?? "", viaDirectory ? "directory" : "", "\(timestamp)",
        ]
        var bytes = Data()
        for field in fields {
            let utf8 = Data(field.utf8)
            bytes.append(contentsOf: "\(utf8.count):".utf8)
            bytes.append(utf8)
        }
        return bytes
    }
}

/// Pairwise WebRTC/UDP matchmaking signal encrypted with `K_AB = HKDF(X25519(myPriv, peerPub))`.
public struct PairwiseSignalMessage: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case offer = "offer"
        case answer = "answer"
        case candidate = "candidate"
        case iceRestart = "ice_restart"
        case bye = "bye"
    }

    /// The sender's ``P2PProtocol/version``. Trusted peers connect without an inbox message, so
    /// this is where they notice a difference (`docs/P2P_PROTOCOL.md` §3.5).
    public let version: Int
    public let kind: Kind
    public let fromPeerID: String
    public let sessionNonce: String
    /// Standard WebRTC SDP string (RFC 8866 / RFC 8841 DataChannel offer or answer).
    public let sdp: String?
    /// Optional trickle ICE candidate line (`a=candidate:...`).
    public let candidate: String?
    /// Optional SDP media ID (`mid`) for trickle ICE candidates.
    public let mid: String?
    /// Unix time in seconds. A message without it does not decode and is dropped.
    public let timestamp: Int64

    public init(
        kind: Kind,
        fromPeerID: String,
        sessionNonce: String,
        sdp: String? = nil,
        candidate: String? = nil,
        mid: String? = nil,
        version: Int = P2PProtocol.version,
        now: Date = Date()
    ) {
        self.version = version
        self.kind = kind
        self.fromPeerID = fromPeerID.lowercased()
        self.sessionNonce = sessionNonce
        self.sdp = sdp
        self.candidate = candidate
        self.mid = mid
        self.timestamp = Int64(now.timeIntervalSince1970)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Peers from before the shared version number send none.
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.fromPeerID = try c.decode(String.self, forKey: .fromPeerID).lowercased()
        if version == P2PProtocol.version {
            self.kind = try c.decode(Kind.self, forKey: .kind)
            self.sessionNonce = try c.decode(String.self, forKey: .sessionNonce)
        } else {
            // Only the version, sender and timestamp of another version's signal are read (§3.0);
            // the rest may have changed. `handlePairwiseEvent` goes no further with it.
            self.kind = (try? c.decode(Kind.self, forKey: .kind)) ?? .bye
            self.sessionNonce = (try? c.decode(String.self, forKey: .sessionNonce)) ?? ""
        }
        self.sdp = try? c.decodeIfPresent(String.self, forKey: .sdp)
        self.candidate = try? c.decodeIfPresent(String.self, forKey: .candidate)
        self.mid = try? c.decodeIfPresent(String.self, forKey: .mid)
        self.timestamp = try c.decode(Int64.self, forKey: .timestamp)
    }

    /// Accepted age, in either direction, of a pairwise signal. It equals the tolerance for
    /// Directory cards. Receivers also remember every signal for at least this long, so a
    /// recorded one cannot be used again (`docs/P2P_PROTOCOL.md` §3.5).
    public static let maxAgeSeconds: Int64 = 300

    public func isFresh(now: Date = Date()) -> Bool {
        let (age, overflow) = Int64(now.timeIntervalSince1970).subtractingReportingOverflow(timestamp)
        return !overflow && age != Int64.min && abs(age) <= Self.maxAgeSeconds
    }

    public func encrypt(with key: SymmetricKey) throws -> String {
        let data = try JSONEncoder().encode(self)
        let sealed = try AES.GCM.seal(data, using: key)
        return sealed.combined!.base64EncodedString()
    }

    public static func decrypt(_ base64: String, with key: SymmetricKey) throws -> PairwiseSignalMessage {
        guard let raw = Data(base64Encoded: base64) else {
            throw P2PIdentityError.invalidBackupFormat
        }
        let box = try AES.GCM.SealedBox(combined: raw)
        let plaintext = try AES.GCM.open(box, using: key)
        return try JSONDecoder().decode(PairwiseSignalMessage.self, from: plaintext)
    }
}

// MARK: - Signaling Transport Protocol

public struct SignalingEvent: Sendable, Equatable {
    public let id: String
    public let topicTag: String
    public let content: String
    public let createdAt: Int64

    public init(id: String, topicTag: String, content: String, createdAt: Int64 = Int64(Date().timeIntervalSince1970)) {
        self.id = id
        self.topicTag = topicTag
        self.content = content
        self.createdAt = createdAt
    }
}

public protocol SignalingTransport: Sendable {
    func start() async
    func stop() async
    func subscribe(topicTag: String, since: Int64?) async
    func unsubscribe(topicTag: String) async
    func publish(topicTag: String, content: String, ephemeral: Bool) async throws
    var events: AsyncStream<SignalingEvent> { get }
    func connectedRelayCount() async -> Int
    /// Returns per-relay connection status and frame counters for monitoring UIs and MCP.
    func relayStatuses() async -> [SignalingRelayStatus]
}

public extension SignalingTransport {
    /// Default fallback for custom or test transports that do not track individual relays.
    func relayStatuses() async -> [SignalingRelayStatus] { [] }
}

// MARK: - InMemorySignalingHub (Deterministic Zero-Network Test Relay)

/// In-memory Nostr-like pub/sub hub supporting retained inbox events (offline delivery)
/// and ephemeral presence/signaling fan-out across multiple `P2PManager` actors in tests.
public actor InMemorySignalingHub {
    private struct Subscriber {
        let id: UUID
        var topics: Set<String>
        let continuation: AsyncStream<SignalingEvent>.Continuation
    }

    private var subscribers: [UUID: Subscriber] = [:]
    private var retainedEvents: [String: [SignalingEvent]] = [:]

    public init() {}

    public func makeClient() -> InMemorySignalingClient {
        InMemorySignalingClient(hub: self)
    }

    fileprivate func register(id: UUID, continuation: AsyncStream<SignalingEvent>.Continuation) {
        subscribers[id] = Subscriber(id: id, topics: [], continuation: continuation)
    }

    fileprivate func unregister(id: UUID) {
        subscribers.removeValue(forKey: id)?.continuation.finish()
    }

    fileprivate func subscribe(id: UUID, topicTag: String, since: Int64?) {
        guard var sub = subscribers[id] else { return }
        sub.topics.insert(topicTag)
        subscribers[id] = sub
        if let history = retainedEvents[topicTag] {
            for ev in history where (since == nil || ev.createdAt >= since!) {
                sub.continuation.yield(ev)
            }
        }
    }

    fileprivate func unsubscribe(id: UUID, topicTag: String) {
        guard var sub = subscribers[id] else { return }
        sub.topics.remove(topicTag)
        subscribers[id] = sub
    }

    fileprivate func publish(topicTag: String, content: String, ephemeral: Bool) {
        let ev = SignalingEvent(
            id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            topicTag: topicTag,
            content: content
        )
        if !ephemeral {
            var list = retainedEvents[topicTag, default: []]
            list.append(ev)
            if list.count > 200 { list.removeFirst(list.count - 200) }
            retainedEvents[topicTag] = list
        }
        for sub in subscribers.values where sub.topics.contains(topicTag) {
            sub.continuation.yield(ev)
        }
    }
}

public final class InMemorySignalingClient: SignalingTransport, @unchecked Sendable {
    private let hub: InMemorySignalingHub
    private let id = UUID()
    public let events: AsyncStream<SignalingEvent>
    private let continuation: AsyncStream<SignalingEvent>.Continuation
    private let lock = NSLock()
    private var started = false

    public init(hub: InMemorySignalingHub) {
        self.hub = hub
        let (stream, cont) = AsyncStream.makeStream(of: SignalingEvent.self)
        self.events = stream
        self.continuation = cont
    }

    public func start() async {
        let shouldReg = lock.withLock { () -> Bool in
            if started { return false }
            started = true
            return true
        }
        if shouldReg {
            await hub.register(id: id, continuation: continuation)
        }
    }

    public func stop() async {
        lock.withLock { started = false }
        await hub.unregister(id: id)
    }

    public func subscribe(topicTag: String, since: Int64?) async {
        await hub.subscribe(id: id, topicTag: topicTag, since: since)
    }

    public func unsubscribe(topicTag: String) async {
        await hub.unsubscribe(id: id, topicTag: topicTag)
    }

    public func publish(topicTag: String, content: String, ephemeral: Bool) async throws {
        await hub.publish(topicTag: topicTag, content: content, ephemeral: ephemeral)
    }

    public func connectedRelayCount() async -> Int {
        lock.withLock { started ? 1 : 0 }
    }

    public func relayStatuses() async -> [SignalingRelayStatus] {
        let isUp = lock.withLock { started }
        return [
            SignalingRelayStatus(
                url: "in-memory://local",
                state: isUp ? .connected : .disconnected,
                lastConnectedAt: isUp ? Date() : nil
            ),
        ]
    }
}

// MARK: - Nostr NIP-01 Event Builder (Real Public Relays)

public enum NostrEventBuilder {
    /// Build a valid NIP-01 signed JSON `["EVENT", {...}]` frame using BIP-340 secp256k1 Schnorr.
    public static func makeSignedEventFrame(
        secretKey32: Data,
        kind: Int,
        topicTag: String,
        content: String,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> (id: String, frame: String)? {
        guard let pubKey = Secp256k1Schnorr.xOnlyPublicKey(fromSecret: secretKey32) else { return nil }
        let pubHex = pubKey.p2pHexString

        // NIP-01 canonical commitment: [0, pubkey, created_at, kind, tags, content]
        // Include a unique "d" tag for NIP-33 parameterized replaceable events (kind 30078)
        let escapedContent = jsonEscape(content)
        var tags = [["t", topicTag]]
        if kind >= 30000 && kind < 40000 {
            let dTag = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
            tags.append(["d", String(dTag)])
        }
        let tagsJSON = serialize(tags: tags)
        let idBytes = eventID(pubkey: pubHex, createdAt: createdAt, kind: kind, tags: tags, content: content)
        let idHex = idBytes.p2pHexString

        var aux = Data(count: 32)
        for i in 0..<32 { aux[i] = UInt8.random(in: 0...255) }
        guard let sig = Secp256k1Schnorr.sign(message32: idBytes, secretKey: secretKey32, auxRand: aux) else {
            return nil
        }
        let sigHex = sig.p2pHexString

        let frame = """
        ["EVENT",{"id":"\(idHex)","pubkey":"\(pubHex)","created_at":\(createdAt),"kind":\(kind),"tags":\(tagsJSON),"content":\(escapedContent),"sig":"\(sigHex)"}]
        """
        return (idHex, frame)
    }

    public static func makeSubscribeFrame(subID: String, topicTag: String, since: Int64?) -> String {
        let sincePart = since.map { ",\"since\":\($0)" } ?? ""
        return "[\"REQ\",\"\(subID)\",{\"kinds\":[20000,30078],\"#t\":[\"\(topicTag)\"]\(sincePart)}]"
    }

    public static func makeCloseFrame(subID: String) -> String {
        "[\"CLOSE\",\"\(subID)\"]"
    }

    /// Parse an incoming NIP-01 `["EVENT", subId, { ... }]` message into a `SignalingEvent`.
    public static func parseEventFrame(_ text: String) -> SignalingEvent? {
        guard let data = text.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
              arr.count >= 3,
              let msgType = arr[0] as? String, msgType == "EVENT",
              let obj = arr[2] as? [String: Any],
              let id = obj["id"] as? String,
              let content = obj["content"] as? String,
              let tags = obj["tags"] as? [[String]] else {
            return nil
        }
        let createdAt = (obj["created_at"] as? NSNumber)?.int64Value ?? Int64(Date().timeIntervalSince1970)
        guard let tTag = tags.first(where: { $0.count >= 2 && $0[0] == "t" })?[1] else {
            return nil
        }
        return SignalingEvent(id: id, topicTag: tTag, content: content, createdAt: createdAt)
    }

    /// Checks that the event in an `["EVENT", subId, { ... }]` message really has the id it
    /// claims and is signed by its public key (NIP-01, "Events and signatures"). Only then may
    /// the id be remembered: a relay could otherwise suppress a real event by sending garbage
    /// under its id first.
    public static func verifyEventFrame(_ text: String) -> Bool {
        guard let arr = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any],
              arr.count >= 3,
              let obj = arr[2] as? [String: Any],
              let id = obj["id"] as? String,
              let pubkey = obj["pubkey"] as? String, let pubkeyBytes = Data(canonicalPeerID: pubkey),
              let createdAt = (obj["created_at"] as? NSNumber)?.int64Value,
              let kind = (obj["kind"] as? NSNumber)?.intValue,
              let tags = obj["tags"] as? [[String]],
              let content = obj["content"] as? String,
              let sig = (obj["sig"] as? String).flatMap({ Data(p2pHexString: $0) }) else {
            return false
        }
        let expected = eventID(pubkey: pubkey, createdAt: createdAt, kind: kind, tags: tags, content: content)
        guard expected.p2pHexString == id else { return false }
        return Secp256k1Schnorr.verify(signature: sig, message32: expected, xOnlyPublicKey: pubkeyBytes)
    }

    /// NIP-01 event id: SHA-256 of `[0,pubkey,created_at,kind,tags,content]` without whitespace.
    private static func eventID(pubkey: String, createdAt: Int64, kind: Int, tags: [[String]], content: String) -> Data {
        let canonical = "[0,\(jsonEscape(pubkey)),\(createdAt),\(kind),\(serialize(tags: tags)),\(jsonEscape(content))]"
        return Data(SHA256.hash(data: Data(canonical.utf8)))
    }

    private static func serialize(tags: [[String]]) -> String {
        "[" + tags.map { "[" + $0.map(jsonEscape).joined(separator: ",") + "]" }.joined(separator: ",") + "]"
    }

    /// JSON string literal with the escapes NIP-01 prescribes for the event id. Other control
    /// characters are written `\u00xx`, as JavaScript's `JSON.stringify` does in the browser.
    private static func jsonEscape(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case _ where scalar.value < 0x20:
                out += "\\u" + String(format: "%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

// MARK: - NostrRelayPool (Real Cross-Platform SwiftNIO WebSocket + TLS Client)

final class NostrWSHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    /// Largest text message accepted, whether it comes in one frame or in fragments
    /// (RFC 6455 §5.4). The upgrader applies the same limit to a single frame.
    static let maxMessageBytes = 1 << 20

    private let onText: @Sendable (String) -> Void
    private let onClose: @Sendable () -> Void
    private var accumulated = ByteBuffer()
    /// Idle periods in a row without anything from the relay, not even a pong.
    private var silentPeriods = 0
    /// The connection is closed when this many periods passed in silence, all but the first after a ping.
    private static let maxSilentPeriods = 3

    init(onText: @escaping @Sendable (String) -> Void, onClose: @escaping @Sendable () -> Void) {
        self.onText = onText
        self.onClose = onClose
    }

    /// Pings a relay that has been quiet, and gives up on one that does not answer.
    ///
    /// A relay legitimately says nothing for hours, and a node that only waits for offers sends
    /// nothing either. If a router drops the mapping or the host's address changes, neither end
    /// then learns that the connection is gone, and offers never arrive. RFC 6455 §5.5.2 gives Ping
    /// for this purpose, and §5.5.3 obliges the relay to answer.
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let idle = event as? IdleStateHandler.IdleStateEvent, idle == .read else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        silentPeriods += 1
        guard silentPeriods < Self.maxSilentPeriods else {
            sigLogger.warning("Closing Nostr relay connection: no answer to pings")
            context.close(promise: nil)
            return
        }
        let ping = WebSocketFrame(fin: true, opcode: .ping, maskKey: Self.randomMaskKey(), data: ByteBuffer())
        context.writeAndFlush(wrapOutboundOut(ping), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        silentPeriods = 0
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text, .continuation:
            var payload = frame.unmaskedData
            guard accumulated.readableBytes + payload.readableBytes <= Self.maxMessageBytes else {
                sigLogger.warning("Closing Nostr relay connection: message larger than \(Self.maxMessageBytes) bytes")
                accumulated = ByteBuffer()
                context.close(promise: nil)
                return
            }
            accumulated.writeBuffer(&payload)
            if frame.fin {
                if let str = accumulated.readString(length: accumulated.readableBytes) {
                    onText(str)
                }
                accumulated.clear()
            }
        case .ping:
            var pongData = frame.unmaskedData
            let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: Self.randomMaskKey(), data: pongData)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
            pongData.clear()
        case .connectionClose:
            context.close(promise: nil)
        default:
            break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        onClose()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }

    static func randomMaskKey() -> WebSocketMaskingKey {
        WebSocketMaskingKey([
            UInt8.random(in: 0...255),
            UInt8.random(in: 0...255),
            UInt8.random(in: 0...255),
            UInt8.random(in: 0...255),
        ])!
    }
}

private final class NostrHTTPUpgradeHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let host: String
    private let path: String

    init(host: String, path: String) {
        self.host = host
        self.path = path
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: host)
        headers.add(name: "User-Agent", value: "AfterTalk/1.0")
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {}
}

/// Cross-platform (macOS + Linux) Nostr WebSocket relay pool using SwiftNIO + NIOSSL.
public actor NostrRelayPool: SignalingTransport {
    private let relayURLs: [String]
    private let pingInterval: TimeAmount
    private let group: MultiThreadedEventLoopGroup
    private let ephemeralNostrSecret: Data

    private var channels: [String: any Channel] = [:]
    private var relayStatusMap: [String: SignalingRelayStatus] = [:]
    private var subscriptions: [String: Int64?] = [:]
    private var seenEventIDs: Set<String> = []
    private var seenOrder: [String] = []
    private var maintainTask: Task<Void, Never>?
    private var isRunning = false

    public nonisolated let events: AsyncStream<SignalingEvent>
    private let continuation: AsyncStream<SignalingEvent>.Continuation

    /// - Parameter pingInterval: Silence after which a relay is pinged. After three times that
    ///   without an answer the connection is closed and made again.
    public init(relayURLs: [String] = TrysteroTopics.defaultRelays, pingInterval: Duration = .seconds(30)) {
        self.relayURLs = relayURLs.isEmpty ? TrysteroTopics.defaultRelays : relayURLs
        self.pingInterval = TimeAmount(pingInterval)
        // Use SwiftNIO's shared singleton event-loop group so `deinit` never has to call
        // blocking `syncShutdownGracefully()` on a Swift cooperative thread.
        self.group = MultiThreadedEventLoopGroup.singleton
        var sec = Data(count: 32)
        for i in 0..<32 { sec[i] = UInt8.random(in: 0...255) }
        self.ephemeralNostrSecret = sec
        let (stream, cont) = AsyncStream.makeStream(of: SignalingEvent.self)
        self.events = stream
        self.continuation = cont
        var initialMap: [String: SignalingRelayStatus] = [:]
        for url in self.relayURLs {
            initialMap[url] = SignalingRelayStatus(url: url, state: .disconnected)
        }
        self.relayStatusMap = initialMap
    }

    private var lifecycleGeneration: UInt64 = 0

    public func start() async {
        guard !isRunning else { return }
        isRunning = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        await withTaskGroup(of: Void.self) { group in
            for url in relayURLs {
                group.addTask {
                    await self.connectRelay(url, expectedGeneration: gen)
                }
            }
        }
        guard isRunning, lifecycleGeneration == gen else { return }
        maintainTask?.cancel()
        maintainTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self else { break }
                await self.reconnectDisconnectedRelays()
            }
        }
    }

    public func stop() async {
        lifecycleGeneration &+= 1
        isRunning = false
        maintainTask?.cancel()
        maintainTask = nil
        let active = Array(channels.values)
        channels.removeAll()
        for url in relayURLs {
            let prev = relayStatusMap[url]
            relayStatusMap[url] = SignalingRelayStatus(
                url: url,
                state: .disconnected,
                lastError: nil,
                lastConnectedAt: prev?.lastConnectedAt,
                eventsReceived: prev?.eventsReceived ?? 0,
                eventsPublished: prev?.eventsPublished ?? 0
            )
        }
        for ch in active {
            try? await ch.close().get()
        }
    }

    public func subscribe(topicTag: String, since: Int64?) async {
        subscriptions[topicTag] = since
        let frame = NostrEventBuilder.makeSubscribeFrame(subID: subID(for: topicTag), topicTag: topicTag, since: since)
        for ch in channels.values {
            sendText(frame, on: ch)
        }
    }

    public func unsubscribe(topicTag: String) async {
        subscriptions.removeValue(forKey: topicTag)
        let frame = NostrEventBuilder.makeCloseFrame(subID: subID(for: topicTag))
        for ch in channels.values {
            sendText(frame, on: ch)
        }
    }

    public func publish(topicTag: String, content: String, ephemeral: Bool) async throws {
        let kind = ephemeral ? 20000 : 30078
        guard let built = NostrEventBuilder.makeSignedEventFrame(
            secretKey32: ephemeralNostrSecret,
            kind: kind,
            topicTag: topicTag,
            content: content
        ) else {
            throw P2PIdentityError.signatureFailed
        }
        recordSeen(built.id)
        for (url, ch) in channels {
            guard ch.isActive else { continue }
            sendText(built.frame, on: ch)
            if let prev = relayStatusMap[url] {
                relayStatusMap[url] = SignalingRelayStatus(
                    url: url,
                    state: .connected,
                    lastError: nil,
                    lastConnectedAt: prev.lastConnectedAt,
                    eventsReceived: prev.eventsReceived,
                    eventsPublished: prev.eventsPublished + 1
                )
            }
        }
    }

    public func connectedRelayCount() async -> Int {
        channels.values.filter(\.isActive).count
    }

    public func relayStatuses() async -> [SignalingRelayStatus] {
        relayURLs.map { url in
            if let existing = relayStatusMap[url] {
                // Reconcile against live channel liveness in case close callback is still queued
                if existing.state == .connected, let ch = channels[url], !ch.isActive {
                    return SignalingRelayStatus(
                        url: url,
                        state: .disconnected,
                        lastError: existing.lastError,
                        lastConnectedAt: existing.lastConnectedAt,
                        eventsReceived: existing.eventsReceived,
                        eventsPublished: existing.eventsPublished
                    )
                }
                return existing
            }
            return SignalingRelayStatus(url: url, state: .disconnected)
        }
    }

    private func reconnectDisconnectedRelays() async {
        guard isRunning else { return }
        let gen = lifecycleGeneration
        for url in relayURLs {
            guard isRunning, lifecycleGeneration == gen else { return }
            if let ch = channels[url], ch.isActive { continue }
            await connectRelay(url, expectedGeneration: gen)
        }
    }

    private func connectRelay(_ urlString: String, expectedGeneration: UInt64? = nil) async {
        guard let url = URL(string: urlString),
              let host = url.host,
              let scheme = url.scheme?.lowercased(),
              (scheme == "wss" || scheme == "ws") else {
            relayStatusMap[urlString] = SignalingRelayStatus(
                url: urlString,
                state: .failed,
                lastError: "Invalid WebSocket URL"
            )
            return
        }
        let prevBeforeConnect = relayStatusMap[urlString]
        relayStatusMap[urlString] = SignalingRelayStatus(
            url: urlString,
            state: .connecting,
            lastError: nil,
            lastConnectedAt: prevBeforeConnect?.lastConnectedAt,
            eventsReceived: prevBeforeConnect?.eventsReceived ?? 0,
            eventsPublished: prevBeforeConnect?.eventsPublished ?? 0
        )
        let useTLS = (scheme == "wss")
        let port = url.port ?? (useTLS ? 443 : 80)
        let path = url.path.isEmpty ? "/" : url.path

        let wsPromise = group.next().makePromise(of: (any Channel).self)
        do {
            let sslContext: NIOSSLContext?
            if useTLS {
                var tlsCfg = TLSConfiguration.makeClientConfiguration()
                tlsCfg.applicationProtocols = ["http/1.1"]
                sslContext = try NIOSSLContext(configuration: tlsCfg)
            } else {
                sslContext = nil
            }

            let pingInterval = pingInterval
            let bootstrap = ClientBootstrap(group: group)
                .connectTimeout(.seconds(6))
                .channelInitializer { [weak self] channel in
                    let pool = self
                    let httpHandler = NostrHTTPUpgradeHandler(host: host, path: path)
                    let wsUpgrader = NIOWebSocketClientUpgrader(
                        requestKey: Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(),
                        maxFrameSize: NostrWSHandler.maxMessageBytes,
                        automaticErrorHandling: true
                    ) { ch, _ in
                        let handler = NostrWSHandler(
                            onText: { text in
                                Task { await pool?.handleRelayText(text, from: urlString) }
                            },
                            onClose: {
                                Task { await pool?.handleRelayClosed(urlString) }
                            }
                        )
                        return ch.eventLoop.makeCompletedFuture {
                            try ch.pipeline.syncOperations.addHandlers([
                                IdleStateHandler(readTimeout: pingInterval), handler
                            ])
                            wsPromise.succeed(ch)
                        }
                    }

                    let config: NIOHTTPClientUpgradeConfiguration = (
                        upgraders: [wsUpgrader],
                        completionHandler: { ctx in
                            ctx.pipeline.removeHandler(httpHandler, promise: nil)
                        }
                    )

                    do {
                        if let sslContext {
                            let sslHandler = try NIOSSLClientHandler(context: sslContext, serverHostname: host)
                            try channel.pipeline.syncOperations.addHandler(sslHandler)
                        }
                        try channel.pipeline.syncOperations.addHTTPClientHandlers(withClientUpgrade: config)
                        try channel.pipeline.syncOperations.addHandler(httpHandler)
                        return channel.eventLoop.makeSucceededVoidFuture()
                    } catch {
                        return channel.eventLoop.makeFailedFuture(error)
                    }
                }

            let rawChannel = try await bootstrap.connect(host: host, port: port).get()
            guard isRunning, expectedGeneration == nil || lifecycleGeneration == expectedGeneration else {
                try? await rawChannel.close().get()
                wsPromise.fail(ChannelError.eof)
                return
            }
            rawChannel.closeFuture.whenComplete { _ in
                wsPromise.fail(ChannelError.eof)
            }
            let upgraded = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<any Channel, any Error>) in
                let timer = rawChannel.eventLoop.scheduleTask(in: .seconds(6)) {
                    wsPromise.fail(ChannelError.connectTimeout(.seconds(6)))
                }
                wsPromise.futureResult.whenComplete { result in
                    timer.cancel()
                    cont.resume(with: result)
                }
            }
            guard isRunning, expectedGeneration == nil || lifecycleGeneration == expectedGeneration else {
                try? await upgraded.close().get()
                return
            }
            channels[urlString] = upgraded
            let prevConnected = relayStatusMap[urlString]
            relayStatusMap[urlString] = SignalingRelayStatus(
                url: urlString,
                state: .connected,
                lastError: nil,
                lastConnectedAt: Date(),
                eventsReceived: prevConnected?.eventsReceived ?? 0,
                eventsPublished: prevConnected?.eventsPublished ?? 0
            )
            sigLogger.info("Connected to Nostr relay \(urlString)")

            for (topic, since) in subscriptions {
                let frame = NostrEventBuilder.makeSubscribeFrame(subID: subID(for: topic), topicTag: topic, since: since)
                sendText(frame, on: upgraded)
            }
        } catch {
            wsPromise.fail(error)
            let prevErr = relayStatusMap[urlString]
            relayStatusMap[urlString] = SignalingRelayStatus(
                url: urlString,
                state: isRunning ? .failed : .disconnected,
                lastError: error.localizedDescription,
                lastConnectedAt: prevErr?.lastConnectedAt,
                eventsReceived: prevErr?.eventsReceived ?? 0,
                eventsPublished: prevErr?.eventsPublished ?? 0
            )
            sigLogger.warning("Nostr relay \(urlString) connect failed: \(error.localizedDescription)")
        }
    }

    private func handleRelayClosed(_ url: String) {
        channels.removeValue(forKey: url)
        let prev = relayStatusMap[url]
        relayStatusMap[url] = SignalingRelayStatus(
            url: url,
            state: .disconnected,
            lastError: prev?.lastError,
            lastConnectedAt: prev?.lastConnectedAt,
            eventsReceived: prev?.eventsReceived ?? 0,
            eventsPublished: prev?.eventsPublished ?? 0
        )
    }

    private func handleRelayText(_ text: String, from relayURL: String) {
        if text.hasPrefix("[\"NOTICE\"") || text.contains(",false,") {
            sigLogger.warning("Nostr relay response: \(text.prefix(240))")
        } else if text.hasPrefix("[\"OK\"") {
            sigLogger.debug("Nostr relay OK: \(text.prefix(180))")
        }
        guard let ev = NostrEventBuilder.parseEventFrame(text) else { return }
        if let prev = relayStatusMap[relayURL] {
            relayStatusMap[relayURL] = SignalingRelayStatus(
                url: relayURL,
                state: prev.state == .disconnected ? .connected : prev.state,
                lastError: nil,
                lastConnectedAt: prev.lastConnectedAt ?? Date(),
                eventsReceived: prev.eventsReceived + 1,
                eventsPublished: prev.eventsPublished
            )
        }
        guard !seenEventIDs.contains(ev.id) else { return }
        guard NostrEventBuilder.verifyEventFrame(text) else {
            sigLogger.debug("Dropping event with a wrong id or signature from \(relayURL)")
            return
        }
        recordSeen(ev.id)
        continuation.yield(ev)
    }

    private func recordSeen(_ id: String) {
        guard seenEventIDs.insert(id).inserted else { return }
        seenOrder.append(id)
        if seenOrder.count > 4096 {
            let evicted = seenOrder.removeFirst()
            seenEventIDs.remove(evicted)
        }
    }

    private func subID(for topicTag: String) -> String {
        "aft-\(topicTag.prefix(12))"
    }

    private func sendText(_ text: String, on channel: any Channel) {
        guard channel.isActive else { return }
        var buf = channel.allocator.buffer(capacity: text.utf8.count)
        buf.writeString(text)
        let frame = WebSocketFrame(fin: true, opcode: .text, maskKey: NostrWSHandler.randomMaskKey(), data: buf)
        channel.writeAndFlush(frame, promise: nil)
    }
}

#endif
