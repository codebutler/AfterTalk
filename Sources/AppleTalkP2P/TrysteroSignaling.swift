// TrysteroSignaling.swift
// AppleTalkP2P
//
// Serverless Trystero-compatible Nostr signaling layer:
// - Public Directory Presence (`aftertalk.directory.v1`, signed Ed25519 + NIP-13 PoW, zero IP/SDP)
// - X25519-sealed Trust Inbox (`trust_request`, `trust_accepted`, `trust_revoked`, `public_hello`)
// - Pairwise ECDH-encrypted WebRTC/UDP matchmaking (`SHA-256("aftertalk.pair.v1:" + sortedPubs)`)
// - Real `NostrRelayPool` (SwiftNIO WebSocket + TLS `wss://`, BIP-340 NIP-01 event signing)
// - Deterministic `InMemorySignalingHub` for zero-network unit & E2E tests

public import Foundation
#if !os(WASI)
public import Crypto
import Logging
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOWebSocket
import NIOSSL

private let sigLogger = Logger(label: "com.codebutler.aftertalk.p2p.signaling")
#endif

// MARK: - Trystero Topic Derivation

public enum TrysteroTopics {
    public static let appID = "aftertalk.v1"
    public static let directoryTopicSeed = "aftertalk.directory.v1"

    /// Default redundant public Nostr relays matching Trystero's Nostr strategy.
    public static let defaultRelays: [String] = [
        "wss://relay.damus.io",
        "wss://nos.lol",
        "wss://relay.primal.net",
    ]

    #if !os(WASI)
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
    #endif

    /// Polite/impolite tie-breaker: lexicographically higher peerID initiates offers.
    public static func isInitiator(localPeerID: String, remotePeerID: String) -> Bool {
        localPeerID.lowercased() > remotePeerID.lowercased()
    }
}

#if !os(WASI)

// MARK: - Signed Signaling Payloads

/// Public presence card published on the Directory topic (NEVER contains IP addresses or SDP).
public struct SignedDirectoryCard: Codable, Equatable, Sendable {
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
        now: Date = Date()
    ) throws {
        self.version = 1
        self.peerID = identity.peerID
        self.encryptionPublicKeyHex = identity.encryptionPublicKey.p2pHexString
        self.displayName = String(displayName.prefix(48))
        self.zoneName = String(zoneName.prefix(32))
        self.note = String(note.prefix(96))
        self.accessMode = accessMode
        self.services = services
        self.timestamp = Int64(now.timeIntervalSince1970)
        let canonical = Self.canonicalBytes(
            version: 1, peerID: identity.peerID, encHex: self.encryptionPublicKeyHex,
            displayName: self.displayName, zoneName: self.zoneName, note: self.note,
            accessMode: accessMode, services: services, timestamp: self.timestamp
        )
        self.powNonce = NIP13PoW.mine(payload: canonical, difficulty: powDifficulty)
        var signedData = canonical
        signedData.append(contentsOf: ":\(self.powNonce)".utf8)
        self.signatureHex = try identity.sign(signedData).p2pHexString
    }

    public func verify(minPowDifficulty: Int = 0, maxAgeSeconds: Int64 = 300, now: Date = Date()) -> Bool {
        guard version == 1,
              let pub = Data(p2pHexString: peerID), pub.count == 32,
              let enc = Data(p2pHexString: encryptionPublicKeyHex), enc.count == 32,
              let sig = Data(p2pHexString: signatureHex), sig.count == 64 else {
            return false
        }
        let nowSec = Int64(now.timeIntervalSince1970)
        if abs(nowSec - timestamp) > maxAgeSeconds { return false }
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

public struct SignedInboxMessage: Codable, Equatable, Sendable {
    public let kind: TrustInboxKind
    public let fromPeerID: String
    public let fromEncryptionPublicKeyHex: String
    public let displayName: String
    public let zoneName: String
    public let note: String
    public let inviteToken: String?
    public let timestamp: Int64
    public let powNonce: UInt64
    public let signatureHex: String

    public init(
        kind: TrustInboxKind,
        identity: NodeIdentity,
        displayName: String,
        zoneName: String,
        note: String = "",
        inviteToken: String? = nil,
        powDifficulty: Int = 12,
        now: Date = Date()
    ) throws {
        self.kind = kind
        self.fromPeerID = identity.peerID
        self.fromEncryptionPublicKeyHex = identity.encryptionPublicKey.p2pHexString
        self.displayName = String(displayName.prefix(48))
        self.zoneName = String(zoneName.prefix(32))
        self.note = String(note.prefix(140))
        self.inviteToken = inviteToken
        self.timestamp = Int64(now.timeIntervalSince1970)
        let canonical = Self.canonicalBytes(
            kind: kind, fromPeerID: identity.peerID, encHex: self.fromEncryptionPublicKeyHex,
            displayName: self.displayName, zoneName: self.zoneName, note: self.note,
            inviteToken: inviteToken, timestamp: self.timestamp
        )
        self.powNonce = (kind == .trustRequest && inviteToken == nil)
            ? NIP13PoW.mine(payload: canonical, difficulty: powDifficulty)
            : 0
        var signedData = canonical
        signedData.append(contentsOf: ":\(self.powNonce)".utf8)
        self.signatureHex = try identity.sign(signedData).p2pHexString
    }

    public func verify(minRequestPowDifficulty: Int = 0) -> Bool {
        guard let pub = Data(p2pHexString: fromPeerID), pub.count == 32,
              let enc = Data(p2pHexString: fromEncryptionPublicKeyHex), enc.count == 32,
              let sig = Data(p2pHexString: signatureHex), sig.count == 64 else {
            return false
        }
        let canonical = Self.canonicalBytes(
            kind: kind, fromPeerID: fromPeerID, encHex: fromEncryptionPublicKeyHex,
            displayName: displayName, zoneName: zoneName, note: note,
            inviteToken: inviteToken, timestamp: timestamp
        )
        if kind == .trustRequest && inviteToken == nil && minRequestPowDifficulty > 0 {
            guard NIP13PoW.verify(payload: canonical, nonce: powNonce, difficulty: minRequestPowDifficulty) else {
                return false
            }
        }
        var signedData = canonical
        signedData.append(contentsOf: ":\(powNonce)".utf8)
        return NodeIdentity.verify(signature: sig, for: signedData, publicKey: pub)
    }

    private static func canonicalBytes(
        kind: TrustInboxKind, fromPeerID: String, encHex: String,
        displayName: String, zoneName: String, note: String,
        inviteToken: String?, timestamp: Int64
    ) -> Data {
        let joined = [
            "inbox", kind.rawValue, fromPeerID.lowercased(), encHex.lowercased(),
            displayName, zoneName, note, inviteToken ?? "", "\(timestamp)"
        ].joined(separator: "|")
        return Data(joined.utf8)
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

    public struct EndpointCandidate: Codable, Equatable, Sendable {
        public let host: String
        public let port: UInt16
        /// `"host"`, `"srflx"`, or `"relay"`
        public let kind: String

        public init(host: String, port: UInt16, kind: String) {
            self.host = host
            self.port = port
            self.kind = kind
        }
    }

    public let kind: Kind
    public let fromPeerID: String
    public let sessionNonce: String
    /// Ephemeral X25519 public key for forward-secret data-plane encryption.
    public let ephemeralPublicKeyHex: String?
    /// Optional WebRTC SDP string (for browser / libdatachannel interop).
    public let sdp: String?
    /// UDP/STUN/TURN endpoint candidates for native hole-punching.
    public let candidates: [EndpointCandidate]
    public let timestamp: Int64

    public init(
        kind: Kind,
        fromPeerID: String,
        sessionNonce: String,
        ephemeralPublicKeyHex: String? = nil,
        sdp: String? = nil,
        candidates: [EndpointCandidate] = [],
        now: Date = Date()
    ) {
        self.kind = kind
        self.fromPeerID = fromPeerID.lowercased()
        self.sessionNonce = sessionNonce
        self.ephemeralPublicKeyHex = ephemeralPublicKeyHex
        self.sdp = sdp
        self.candidates = candidates
        self.timestamp = Int64(now.timeIntervalSince1970)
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

/// Live connection state and counters for a single Nostr/Trystero signaling relay.
///
#endif

/// Tracks WebSocket transport lifecycle (`wss://` NIP-01 relay sessions per Trystero signaling
/// spec) so the GUI `P2P Activity` window and MCP `p2p_status` tool can inspect individual
/// relays rather than only an aggregate count.
public struct SignalingRelayStatus: Equatable, Sendable, Codable {
    /// Connection lifecycle state for a signaling relay endpoint.
    public enum State: String, Equatable, Sendable, Codable {
        case disconnected
        case connecting
        case connected
        case failed

        /// Human-readable status label for Classic Mac OS Platinum tables.
        public var displayLabel: String {
            switch self {
            case .disconnected: return "Disconnected"
            case .connecting: return "Connecting..."
            case .connected: return "Connected"
            case .failed: return "Error"
            }
        }
    }

    /// WebSocket relay URL (for example, `wss://relay.damus.io`).
    public let url: String
    /// Current connection state of this relay.
    public let state: State
    /// Last transport or handshake error, if any.
    public let lastError: String?
    /// Timestamp when this relay most recently completed WebSocket upgrade.
    public let lastConnectedAt: Date?
    /// Count of NIP-01 `EVENT` frames received from this relay during the current run.
    public let eventsReceived: Int
    /// Count of signed NIP-01 `EVENT` frames published to this relay during the current run.
    public let eventsPublished: Int

    public init(
        url: String,
        state: State,
        lastError: String? = nil,
        lastConnectedAt: Date? = nil,
        eventsReceived: Int = 0,
        eventsPublished: Int = 0
    ) {
        self.url = url
        self.state = state
        self.lastError = lastError
        self.lastConnectedAt = lastConnectedAt
        self.eventsReceived = eventsReceived
        self.eventsPublished = eventsPublished
    }
}

#if !os(WASI)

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
        let tagsJSON: String
        if kind >= 30000 && kind < 40000 {
            let dTag = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
            tagsJSON = "[[\"t\",\"\(topicTag)\"],[\"d\",\"\(dTag)\"]]"
        } else {
            tagsJSON = "[[\"t\",\"\(topicTag)\"]]"
        }
        let canonical = "[0,\"\(pubHex)\",\(createdAt),\(kind),\(tagsJSON),\(escapedContent)]"
        let idBytes = Data(SHA256.hash(data: Data(canonical.utf8)))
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

    private static func jsonEscape(_ string: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        if let encoded = try? encoder.encode(string),
           let str = String(data: encoded, encoding: .utf8) {
            return str
        }
        return "\"\""
    }
}

// MARK: - NostrRelayPool (Real Cross-Platform SwiftNIO WebSocket + TLS Client)

private final class NostrWSHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let onText: @Sendable (String) -> Void
    private let onClose: @Sendable () -> Void
    private var accumulated = ByteBuffer()

    init(onText: @escaping @Sendable (String) -> Void, onClose: @escaping @Sendable () -> Void) {
        self.onText = onText
        self.onClose = onClose
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text, .continuation:
            var payload = frame.unmaskedData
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

    public init(relayURLs: [String] = TrysteroTopics.defaultRelays) {
        self.relayURLs = relayURLs.isEmpty ? TrysteroTopics.defaultRelays : relayURLs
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

    public func start() async {
        guard !isRunning else { return }
        isRunning = true
        await withTaskGroup(of: Void.self) { group in
            for url in relayURLs {
                group.addTask {
                    await self.connectRelay(url)
                }
            }
        }
        maintainTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self else { break }
                await self.reconnectDisconnectedRelays()
            }
        }
    }

    public func stop() async {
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
        for url in relayURLs {
            if let ch = channels[url], ch.isActive { continue }
            await connectRelay(url)
        }
    }

    private func connectRelay(_ urlString: String) async {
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

            let bootstrap = ClientBootstrap(group: group)
                .connectTimeout(.seconds(6))
                .channelInitializer { [weak self] channel in
                    let pool = self
                    let httpHandler = NostrHTTPUpgradeHandler(host: host, path: path)
                    let wsUpgrader = NIOWebSocketClientUpgrader(
                        requestKey: Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(),
                        maxFrameSize: 1 << 20,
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
                        return ch.pipeline.addHandler(handler).map {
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
        guard recordSeen(ev.id) else { return }
        continuation.yield(ev)
    }

    @discardableResult
    private func recordSeen(_ id: String) -> Bool {
        if seenEventIDs.contains(id) { return false }
        seenEventIDs.insert(id)
        seenOrder.append(id)
        if seenOrder.count > 4096 {
            let evicted = seenOrder.removeFirst()
            seenEventIDs.remove(evicted)
        }
        return true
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
