// TrysteroSignaling.swift
// AppleTalkP2P
//
// Serverless Trystero-compatible Nostr signaling layer (the messages are in `P2PMessages.swift`):
// - Topics
// - Real `NostrRelayPool` (SwiftNIO WebSocket + TLS `wss://`, BIP-340 NIP-01 event signing)
// - Deterministic `InMemorySignalingHub` for zero-network unit & E2E tests

#if !os(WASI)

public import Foundation
import Crypto
import HybridCrypto
import Logging
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOWebSocket
import NIOSSL
import Utilities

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
        return topicHash("aftertalk.pair.v2:\(lo):\(hi)")
    }

    /// The Trust Inbox of a peer.
    public static func inboxTag(for peerID: String) -> String {
        topicHash("aftertalk.inbox.v2:\(peerID.lowercased())")
    }

    /// Where a peer publishes its keys (`docs/P2P_PROTOCOL.md` §3.2.1). Only those who know its peer
    /// ID can find them.
    public static func keyCardTag(for peerID: String) -> String {
        topicHash("aftertalk.keycard.v2:\(peerID.lowercased())")
    }
}

// MARK: - Signaling Transport Protocol

/// A message from a relay, addressed to a topic.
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

/// Exchanges messages by topic so that two peers can set up a connection (`docs/P2P_PROTOCOL.md`).
public protocol SignalingTransport: Sendable {
    func start() async
    func stop() async
    /// Replaces the relays in use. While running, returns once each new relay is connected or failed.
    func setRelays(_ urls: [String]) async
    func subscribe(topicTag: String, since: Int64?) async
    func unsubscribe(topicTag: String) async
    func publish(topicTag: String, content: String, ephemeral: Bool) async throws
    /// Publishes an event that relays store, and returns whether a relay said that it took it
    /// (NIP-01, `["OK", <event id>, true, ...]`).
    func publishConfirmed(topicTag: String, content: String) async throws -> Bool
    /// Publishes an event that relays store in place of the one published before with the same
    /// topic and secret (NIP-01, addressable events).
    func publishReplacing(topicTag: String, content: String, nostrSecret: Data) async throws
    var events: AsyncStream<SignalingEvent> { get }
    func connectedRelayCount() async -> Int
    /// Returns per-relay connection status and frame counters for monitoring UIs and MCP.
    func relayStatuses() async -> [SignalingRelayStatus]
}

public extension SignalingTransport {
    /// Default for transports without relays.
    func setRelays(_: [String]) async {}
    /// Default for transports without relays' answers.
    func publishConfirmed(topicTag: String, content: String) async throws -> Bool {
        try await publish(topicTag: topicTag, content: content, ephemeral: false)
        return await connectedRelayCount() > 0
    }
    /// Default fallback for custom or test transports that do not track individual relays.
    func relayStatuses() async -> [SignalingRelayStatus] { [] }
}

// MARK: - InMemorySignalingHub (Deterministic Zero-Network Test Relay)

/// In-memory Nostr-like pub/sub hub supporting retained inbox events (offline delivery)
/// and ephemeral presence/signaling fan-out across multiple `P2PManager` actors in tests.
public actor InMemorySignalingHub {
    /// A client and the topics that it listens to.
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

    fileprivate func publish(topicTag: String, content: String, ephemeral: Bool, replacing: Bool = false) {
        if replacing { retainedEvents[topicTag] = nil }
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

/// The events of a signaling transport, as a new stream for each time it is started.
///
/// Cancelling the task that waits for the next element ends an `AsyncStream` for good, so a node that
/// is stopped and started again cannot go on with the old one.
private final class SignalingEventStream: Sendable {
    private typealias Stream = (stream: AsyncStream<SignalingEvent>, continuation: AsyncStream<SignalingEvent>.Continuation)

    private let policy: AsyncStream<SignalingEvent>.Continuation.BufferingPolicy
    private let current: Locked<Stream>

    init(policy: AsyncStream<SignalingEvent>.Continuation.BufferingPolicy = .unbounded) {
        self.policy = policy
        current = Locked(AsyncStream.makeStream(of: SignalingEvent.self, bufferingPolicy: policy))
    }

    var events: AsyncStream<SignalingEvent> { current.withLock { $0.stream } }
    var continuation: AsyncStream<SignalingEvent>.Continuation { current.withLock { $0.continuation } }

    func renew() {
        let old = current.withLock { current in
            defer { current = AsyncStream.makeStream(of: SignalingEvent.self, bufferingPolicy: policy) }
            return current.continuation
        }
        old.finish()
    }
}

/// Signaling between nodes in one process, for tests.
public final class InMemorySignalingClient: SignalingTransport, Sendable {
    private let hub: InMemorySignalingHub
    private let id = UUID()
    private let eventStream = SignalingEventStream()
    public var events: AsyncStream<SignalingEvent> { eventStream.events }
    private let started = Locked(false)

    public init(hub: InMemorySignalingHub) {
        self.hub = hub
    }

    public func start() async {
        let shouldReg = started.withLock { started in
            if started { return false }
            started = true
            return true
        }
        if shouldReg {
            await hub.register(id: id, continuation: eventStream.continuation)
        }
    }

    public func stop() async {
        guard started.withLock({ started in defer { started = false }; return started }) else { return }
        await hub.unregister(id: id)
        eventStream.renew()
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

    public func publishReplacing(topicTag: String, content: String, nostrSecret _: Data) async throws {
        await hub.publish(topicTag: topicTag, content: content, ephemeral: false, replacing: true)
    }

    public func connectedRelayCount() async -> Int {
        started.withLock { $0 ? 1 : 0 }
    }

    public func relayStatuses() async -> [SignalingRelayStatus] {
        let isUp = started.withLock { $0 }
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

/// Builds and checks the signed events that Nostr relays carry (NIP-01).
public enum NostrEventBuilder {
    /// Build a valid NIP-01 signed JSON `["EVENT", {...}]` frame using BIP-340 secp256k1 Schnorr.
    ///
    /// - Parameter identifier: The `d` tag of a stored event. Relays keep one event per secret, kind
    ///   and identifier, so nil, for a random one, keeps earlier events.
    public static func makeSignedEventFrame(
        secretKey32: Data,
        kind: Int,
        topicTag: String,
        content: String,
        identifier: String? = nil,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> (id: String, frame: String)? {
        guard let pubKey = Secp256k1Schnorr.xOnlyPublicKey(fromSecret: secretKey32) else { return nil }
        let pubHex = pubKey.p2pHexString

        // NIP-01 canonical commitment: [0, pubkey, created_at, kind, tags, content]
        // Include a unique "d" tag for NIP-33 parameterized replaceable events (kind 30078)
        let escapedContent = jsonEscape(content)
        var tags = [["t", topicTag]]
        if kind >= 30000 && kind < 40000 {
            let random = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
            tags.append(["d", identifier ?? String(random)])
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
    /// A relay's answer to a published event: `["OK", <event id>, <true|false>, <message>]` (NIP-01).
    static func parseOKFrame(_ text: String) -> (id: String, accepted: Bool)? {
        guard let frame = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any], frame.count >= 3,
              frame[0] as? String == "OK", let id = frame[1] as? String, let accepted = frame[2] as? Bool else { return nil }
        return (id, accepted)
    }

    /// The end of a subscription by the relay: `["CLOSED", <subscription id>, <reason>]` (NIP-01).
    static func parseClosedFrame(_ text: String) -> (subID: String, reason: String)? {
        guard text.contains("\"CLOSED\""),  // Most frames are events, which are parsed elsewhere
              let frame = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any], frame.count >= 2,
              frame[0] as? String == "CLOSED", let subID = frame[1] as? String else { return nil }
        return (subID, frame.count > 2 ? frame[2] as? String ?? "" : "")
    }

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

/// Puts the text messages of a relay's WebSocket together from its frames (RFC 6455).
///
/// `@unchecked`: SwiftNIO calls a handler only on its connection's event loop, which keeps its variables safe.
final class NostrWSHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    /// Largest text message accepted, whether it comes in one frame or in fragments
    /// (RFC 6455 §5.4). The upgrader applies the same limit to a single frame.
    static let maxMessageBytes = 1 << 20

    /// Most bytes of messages that wait to be handled. Then nothing more is read, so that a relay that sends
    /// faster than its messages can be checked fills its own memory and not ours.
    static let maxWaitingBytes = 4 << 20
    /// What a message counts on top of its text.
    private static let messageOverhead = 1024

    private let onText: @Sendable (String) async -> Void
    private let onClose: @Sendable () -> Void
    private var accumulated = ByteBuffer()
    private var waitingBytes = 0
    private var isPaused = false
    /// A ping that arrived while the channel could not be written, held so its pong goes out once
    /// writability returns rather than being lost (RFC 6455 §5.5.2). Only the newest is kept; §5.5.3
    /// lets a single pong answer the pings before it.
    private var pendingPong: ByteBuffer?
    /// Idle periods in a row without anything from the relay, not even a pong.
    private var silentPeriods = 0
    /// The connection is closed when this many periods passed in silence, all but the first after a ping.
    private static let maxSilentPeriods = 3

    init(onText: @escaping @Sendable (String) async -> Void, onClose: @escaping @Sendable () -> Void) {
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
                    handle(str, on: context.channel)
                }
                accumulated.clear()
            }
        case .ping:
            // While the outbound buffer is over its high-water mark, a pong would only pile on more
            // unwritten data, so hold the newest ping's payload and answer once the channel drains
            // (see channelWritabilityChanged). A single pong answers the pings before it (RFC 6455
            // §5.5.3). This mirrors the LAN WebSocket server's ping handling.
            guard context.channel.isWritable else {
                pendingPong = frame.unmaskedData
                break
            }
            sendPong(frame.unmaskedData, on: context)
        case .connectionClose:
            context.close(promise: nil)
        default:
            break
        }
    }

    /// Sends a held pong once the channel can take writes again, so a ping that arrived during
    /// backpressure is still answered and the relay does not close the connection on a missed
    /// keepalive (RFC 6455 §5.5.2).
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable, let payload = pendingPong {
            pendingPong = nil
            sendPong(payload, on: context)
        }
        context.fireChannelWritabilityChanged()
    }

    private func sendPong(_ payload: ByteBuffer, on context: ChannelHandlerContext) {
        var data = payload
        let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: Self.randomMaskKey(), data: data)
        context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        data.clear()
    }

    private func handle(_ text: String, on channel: any Channel) {
        let size = text.utf8.count + Self.messageOverhead
        waitingBytes += size
        if waitingBytes > Self.maxWaitingBytes, !isPaused {
            isPaused = true
            channel.setOption(.autoRead, value: false).whenFailure { _ in channel.close(promise: nil) }
        }
        Task { [onText] in
            await onText(text)
            channel.eventLoop.execute {
                self.waitingBytes -= size
                guard self.isPaused, self.waitingBytes <= Self.maxWaitingBytes / 2 else { return }
                self.isPaused = false
                self.silentPeriods = 0
                channel.setOption(.autoRead, value: true).whenFailure { _ in channel.close(promise: nil) }
            }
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

/// Sends the request that turns the connection to a relay into a WebSocket.
private final class NostrHTTPUpgradeHandler: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let hostHeader: String
    private let path: String

    init(hostHeader: String, path: String) {
        self.hostHeader = hostHeader
        self.path = path
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: hostHeader)
        headers.add(name: "User-Agent", value: "AfterTalk/1.0")
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {}
}

/// Where a relay's address leads, as the connection and the WebSocket request need it.
private struct RelayEndpoint {
    let useTLS: Bool
    let host: String
    let port: Int
    let hostHeader: String
    /// For TLS. `nil` when the address has no name.
    let serverName: String?
    let path: String

    init?(_ urlString: String) {
        guard let url = URL(string: urlString),
              let host = url.host,
              let scheme = url.scheme?.lowercased(),
              (scheme == "wss" || scheme == "ws") else {
            return nil
        }
        self.host = host
        useTLS = scheme == "wss"
        let defaultPort = useTLS ? 443 : 80
        port = url.port ?? defaultPort
        // An IPv6 address in brackets, and the port unless it is the scheme's own (RFC 9110 §7.2).
        let headerHost = host.contains(":") ? "[\(host)]" : host
        hostHeader = port == defaultPort ? headerHost : "\(headerHost):\(port)"
        // The server name extension takes names only, no IP addresses (RFC 6066 §3).
        serverName = (try? SocketAddress(ipAddress: host, port: 0)) == nil ? host : nil
        // The request target as it was written, with its query (RFC 6455 §3 and §4.1, RFC 3986 §2.1).
        let components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        let encodedPath = components?.percentEncodedPath ?? ""
        path = (encodedPath.isEmpty ? "/" : encodedPath) + (components?.percentEncodedQuery.map { "?\($0)" } ?? "")
    }
}

/// Cross-platform (macOS + Linux) Nostr WebSocket relay pool using SwiftNIO + NIOSSL.
public actor NostrRelayPool: SignalingTransport {
    private var relayURLs: [String]
    private let pingInterval: TimeAmount
    private let group: MultiThreadedEventLoopGroup
    private let ephemeralNostrSecret: Data

    private var channels: [String: any Channel] = [:]
    private var relayStatusMap: [String: SignalingRelayStatus] = [:]
    private var subscriptions: [String: Int64?] = [:]
    private var seenEventIDs: Set<String> = []
    private var seenOrder: [String] = []
    /// Events that wait for a relay's `OK`, and the relays that have not answered yet.
    private var confirmations: [String: (relays: Set<String>, answer: CheckedContinuation<Bool, Never>)] = [:]
    private static let confirmationTimeout: Duration = .seconds(5)
    /// The subscriptions that a relay has ended since it was connected, by relay and topic.
    private var closedSubscriptions: [String: [String: (count: Int, isWaiting: Bool)]] = [:]
    private let resubscribePause: Duration
    private var maintainTask: Task<Void, Never>?
    private var isRunning = false

    /// Holds few events, because ``deliver(_:)`` waits for room.
    private nonisolated let eventStream = SignalingEventStream(policy: .bufferingOldest(64))
    public nonisolated var events: AsyncStream<SignalingEvent> { eventStream.events }

    /// - Parameter pingInterval: Silence after which a relay is pinged. After three times that
    ///   without an answer the connection is closed and made again.
    /// - Parameter resubscribePause: Time before a subscription that a relay has ended is opened again. It doubles
    ///   each time, up to 16 times as long.
    public init(relayURLs: [String] = TrysteroTopics.defaultRelays, pingInterval: Duration = .seconds(30),
                resubscribePause: Duration = .seconds(30)) {
        self.relayURLs = TrysteroTopics.effectiveRelays(relayURLs)
        self.pingInterval = TimeAmount(pingInterval)
        self.resubscribePause = resubscribePause
        // Use SwiftNIO's shared singleton event-loop group so `deinit` never has to call
        // blocking `syncShutdownGracefully()` on a Swift cooperative thread.
        self.group = MultiThreadedEventLoopGroup.singleton
        var sec = Data(count: 32)
        for i in 0..<32 { sec[i] = UInt8.random(in: 0...255) }
        self.ephemeralNostrSecret = sec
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
        if isRunning {
            // The next start is a new beginning: its owner subscribes again, and what was still
            // unread must not count as seen.
            eventStream.renew()
            subscriptions.removeAll()
            seenEventIDs.removeAll()
            seenOrder.removeAll()
        }
        isRunning = false
        maintainTask?.cancel()
        maintainTask = nil
        for id in Array(confirmations.keys) { confirm(id, false) }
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

    /// Leaves the relays that are not in `urls` and connects to the new ones, which get the same
    /// subscriptions. An empty list means the default relays, as in `init`.
    public func setRelays(_ urls: [String]) async {
        let previous = relayURLs
        relayURLs = TrysteroTopics.effectiveRelays(urls)
        for url in Set(previous).subtracting(relayURLs) {
            relayStatusMap.removeValue(forKey: url)
            channels.removeValue(forKey: url)?.close(promise: nil)
        }
        guard isRunning else { return }
        let gen = lifecycleGeneration
        await withTaskGroup(of: Void.self) { group in
            for url in Set(relayURLs).subtracting(previous) {
                group.addTask { await self.connectRelay(url, expectedGeneration: gen) }
            }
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
        try send(NostrEventBuilder.makeSignedEventFrame(
            secretKey32: ephemeralNostrSecret, kind: ephemeral ? 20000 : 30078, topicTag: topicTag, content: content
        ))
    }

    public func publishReplacing(topicTag: String, content: String, nostrSecret: Data) async throws {
        try send(NostrEventBuilder.makeSignedEventFrame(
            secretKey32: nostrSecret, kind: 30078, topicTag: topicTag, content: content, identifier: topicTag
        ))
    }

    public func publishConfirmed(topicTag: String, content: String) async throws -> Bool {
        let event = NostrEventBuilder.makeSignedEventFrame(
            secretKey32: ephemeralNostrSecret, kind: 30078, topicTag: topicTag, content: content
        )
        let relays = try send(event)
        guard let id = event?.id, !relays.isEmpty else { return false }
        return await withCheckedContinuation { answer in
            confirmations[id] = (relays, answer)
            Task {
                try? await Task.sleep(for: Self.confirmationTimeout)
                self.confirm(id, false)
            }
        }
    }

    private func confirm(_ id: String, _ accepted: Bool) {
        confirmations.removeValue(forKey: id)?.answer.resume(returning: accepted)
    }

    /// The event fails once no relay is left that could still take it.
    private func refuse(_ id: String, by relay: String) {
        confirmations[id]?.relays.remove(relay)
        if confirmations[id]?.relays.isEmpty == true { confirm(id, false) }
    }

    /// Sends an event to every connected relay and returns their addresses.
    @discardableResult
    private func send(_ event: (id: String, frame: String)?) throws -> Set<String> {
        guard let built = event else { throw P2PIdentityError.signatureFailed }
        recordSeen(built.id)
        var relays: Set<String> = []
        for (url, ch) in channels {
            guard ch.isActive else { continue }
            sendText(built.frame, on: ch)
            relays.insert(url)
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
        return relays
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
        guard let endpoint = RelayEndpoint(urlString) else {
            relayStatusMap[urlString] = SignalingRelayStatus(
                url: urlString,
                state: .failed,
                lastError: "Invalid WebSocket URL"
            )
            return
        }
        noteRelayState(.connecting, of: urlString)

        let wsPromise = group.next().makePromise(of: (any Channel).self)
        // Kept so that a connection whose WebSocket upgrade fails or stalls is closed, not leaked.
        var openedChannel: (any Channel)?
        do {
            let bootstrap = try upgradingBootstrap(to: endpoint, urlString: urlString, promise: wsPromise)
            let rawChannel = try await bootstrap.connect(host: endpoint.host, port: endpoint.port).get()
            openedChannel = rawChannel
            guard isRunning, expectedGeneration == nil || lifecycleGeneration == expectedGeneration else {
                try? await rawChannel.close().get()
                wsPromise.fail(ChannelError.eof)
                return
            }
            rawChannel.closeFuture.whenComplete { _ in
                wsPromise.fail(ChannelError.eof)
            }
            let upgraded = try await Self.upgradedChannel(wsPromise, on: rawChannel)
            // The relay may have been removed, or connected by another attempt, in the meantime.
            guard isRunning, expectedGeneration == nil || lifecycleGeneration == expectedGeneration,
                  relayURLs.contains(urlString), channels[urlString]?.isActive != true else {
                try? await upgraded.close().get()
                return
            }
            channels[urlString] = upgraded
            closedSubscriptions[urlString] = nil
            noteRelayState(.connected, of: urlString, connectedAt: Date())
            sigLogger.info("Connected to Nostr relay \(urlString)")

            for (topic, since) in subscriptions {
                let frame = NostrEventBuilder.makeSubscribeFrame(subID: subID(for: topic), topicTag: topic, since: since)
                sendText(frame, on: upgraded)
            }
        } catch {
            wsPromise.fail(error)
            openedChannel?.close(promise: nil)
            guard relayURLs.contains(urlString), channels[urlString]?.isActive != true else { return }
            noteRelayState(isRunning ? .failed : .disconnected, of: urlString, error: error.localizedDescription)
            sigLogger.warning("Nostr relay \(urlString) connect failed: \(error.localizedDescription)")
        }
    }

    /// Changes what is known about a relay's connection and keeps its counts.
    ///
    /// - Parameter connectedAt: When the connection was made. `nil` keeps the time of the last one.
    private func noteRelayState(
        _ state: SignalingRelayStatus.State,
        of urlString: String,
        error: String? = nil,
        connectedAt: Date? = nil
    ) {
        let previous = relayStatusMap[urlString]
        relayStatusMap[urlString] = SignalingRelayStatus(
            url: urlString,
            state: state,
            lastError: error,
            lastConnectedAt: connectedAt ?? previous?.lastConnectedAt,
            eventsReceived: previous?.eventsReceived ?? 0,
            eventsPublished: previous?.eventsPublished ?? 0
        )
    }

    /// Prepares a connection that becomes a WebSocket by itself and then fulfils `promise`.
    private func upgradingBootstrap(
        to endpoint: RelayEndpoint,
        urlString: String,
        promise wsPromise: EventLoopPromise<any Channel>
    ) throws -> ClientBootstrap {
        let sslContext: NIOSSLContext?
        if endpoint.useTLS {
            var tlsCfg = TLSConfiguration.makeHybridClientConfiguration()
            tlsCfg.applicationProtocols = ["http/1.1"]
            sslContext = try NIOSSLContext(configuration: tlsCfg)
        } else {
            sslContext = nil
        }

        let pingInterval = pingInterval
        return ClientBootstrap(group: group)
            .connectTimeout(.seconds(6))
            .channelInitializer { [weak self] channel in
                let pool = self
                let httpHandler = NostrHTTPUpgradeHandler(hostHeader: endpoint.hostHeader, path: endpoint.path)
                let wsUpgrader = NIOWebSocketClientUpgrader(
                    requestKey: Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(),
                    maxFrameSize: NostrWSHandler.maxMessageBytes,
                    automaticErrorHandling: true
                ) { ch, _ in
                    let handler = NostrWSHandler(
                        onText: { text in await pool?.handleRelayText(text, from: urlString) },
                        onClose: {
                            Task { await pool?.handleRelayClosed(urlString, channel: ch) }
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
                        let sslHandler = try NIOSSLClientHandler(context: sslContext, serverHostname: endpoint.serverName)
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    try channel.pipeline.syncOperations.addHTTPClientHandlers(withClientUpgrade: config)
                    try channel.pipeline.syncOperations.addHandler(httpHandler)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
    }

    private static func upgradedChannel(
        _ wsPromise: EventLoopPromise<any Channel>,
        on rawChannel: any Channel
    ) async throws -> any Channel {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<any Channel, any Error>) in
            let timer = rawChannel.eventLoop.scheduleTask(in: .seconds(6)) {
                wsPromise.fail(ChannelError.connectTimeout(.seconds(6)))
            }
            wsPromise.futureResult.whenComplete { result in
                timer.cancel()
                cont.resume(with: result)
            }
        }
    }

    private func handleRelayClosed(_ url: String, channel: any Channel) {
        // The news of an old connection's end can arrive after its replacement was opened.
        if let current = channels[url], current !== channel { return }
        for id in Array(confirmations.keys) { refuse(id, by: url) }
        guard relayURLs.contains(url) else { return }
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

    private func handleRelayText(_ text: String, from relayURL: String) async {
        if text.hasPrefix("[\"NOTICE\"") || text.contains(",false,") {
            sigLogger.warning("Nostr relay response: \(text.prefix(240))")
        } else if text.hasPrefix("[\"OK\"") {
            sigLogger.debug("Nostr relay OK: \(text.prefix(180))")
        }
        if !confirmations.isEmpty, let answer = NostrEventBuilder.parseOKFrame(text) {
            if answer.accepted { confirm(answer.id, true) } else { refuse(answer.id, by: relayURL) }
            return
        }
        if let closed = NostrEventBuilder.parseClosedFrame(text) {
            subscriptionEnded(closed.subID, by: relayURL, reason: closed.reason)
            return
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
        await deliver(ev)
    }

    /// Hands an event on once the reader has room for it. Until then the relay's message counts as waiting.
    private func deliver(_ event: SignalingEvent) async {
        let generation = lifecycleGeneration
        while isRunning, lifecycleGeneration == generation, case .dropped = eventStream.continuation.yield(event) {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func recordSeen(_ id: String) {
        guard seenEventIDs.insert(id).inserted else { return }
        seenOrder.append(id)
        if seenOrder.count > 4096 {
            let evicted = seenOrder.removeFirst()
            seenEventIDs.remove(evicted)
        }
    }

    /// A relay may end a subscription when it has too many, or for a while. Without a new one, messages on the topic
    /// would no longer arrive through it although it stays connected.
    private func subscriptionEnded(_ id: String, by relayURL: String, reason: String) {
        guard let topic = subscriptions.keys.first(where: { subID(for: $0) == id }),
              let channel = channels[relayURL] else { return }
        let (count, isWaiting) = closedSubscriptions[relayURL]?[topic] ?? (0, false)
        guard !isWaiting else { return }
        sigLogger.warning("Nostr relay \(relayURL) ended a subscription: \(reason.prefix(200))")
        closedSubscriptions[relayURL, default: [:]][topic] = (count + 1, true)
        let pause = resubscribePause * (1 << min(count, 4))
        Task { [weak self] in
            try? await Task.sleep(for: pause)
            await self?.subscribeAgain(to: topic, on: channel, of: relayURL)
        }
    }

    private func subscribeAgain(to topic: String, on channel: any Channel, of relayURL: String) {
        // A new connection has subscribed to everything.
        guard channels[relayURL] === channel else { return }
        closedSubscriptions[relayURL]?[topic]?.isWaiting = false
        guard let since = subscriptions[topic] else { return }
        sendText(NostrEventBuilder.makeSubscribeFrame(subID: subID(for: topic), topicTag: topic, since: since), on: channel)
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
