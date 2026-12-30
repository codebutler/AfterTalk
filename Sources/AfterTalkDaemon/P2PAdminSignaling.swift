// P2PAdminSignaling.swift
// AfterTalkDaemon
//
// Real end-to-end P2P WebRTC `"admin"` DataChannel signaling over Nostr NIP-01
// WebSocket relays (`NostrRelayPool`) for headless remote daemon management
// (Issue #409):
// - Deterministic daemon admin topic:
//     `SHA-256("aftertalk.admin.v1:" + daemonPeerIDHex.lowercased())`
// - Ephemeral NIP-01 kind 20000 SDP offer/answer exchange (`admin_offer` /
//   `admin_answer`) between native `WebRTCDataChannelTransport` (libdatachannel)
//   and either another native `aft` / AfterTalk app OR Browser `/admin/`
//   (`RTCPeerConnection` in Chromium/Firefox/Safari).
// - Once the DTLS 1.2 + SCTP ordered/reliable `"admin"` DataChannel opens,
//   runs the exact same Plane 1 CBOR (`0x01`) + Plane 2 Binary Tunnel (`0x02`)
//   session (`LocalAdminControlServer.runAdminSession`) as local/WSS transports.
//   Nostr relays never see `oneTimeSecret`, credentials, or control payloads.
//
// A relay, or anyone who posts to the topic, can read and replace events. Each SDP is therefore
// signed with the sender's Ed25519 key, the answer is tied to one offer, and the admin handshake
// (AdminHandshake.swift) is bound to both SDPs. Unsigned messages are ignored, never accepted
// as a fallback.

#if !os(WASI)

public import Foundation
import Logging
public import AppleTalkP2P

private let p2pAdminLogger = Logger(label: "com.codebutler.aftertalk.daemon.p2p-admin")

// MARK: - Signaling Topic & Relay Configuration

/// Deterministic topic and relay helpers shared by ``P2PAdminSignalingServer``
/// and ``P2PAdminSignalingClient`` (matching `scripts/wasm/admin/admin-webrtc.mjs`).
public enum P2PAdminSignalingConfig {
    /// Computes the Nostr `#t` topic tag for a daemon's 32-byte Ed25519 peer ID (hex).
    public static func topicTag(daemonPeerIDHex: String) -> String {
        TrysteroTopics.topicHash("aftertalk.admin.v1:\(daemonPeerIDHex.lowercased())")
    }

    /// Resolves Nostr relay URLs from explicit CLI/config input, `AFTERTALK_NOSTR_RELAYS`
    /// environment variable, or `TrysteroTopics.defaultRelays`.
    public static func resolveRelays(explicit: String? = nil) -> [String] {
        let raw = explicit?.trimmingCharacters(in: .whitespacesAndNewlines)
        let source: String? = (raw?.isEmpty == false)
            ? raw
            : ProcessInfo.processInfo.environment["AFTERTALK_NOSTR_RELAYS"]
        if let source, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = source
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !parsed.isEmpty { return parsed }
        }
        return TrysteroTopics.defaultRelays
    }

    /// Returns `true` when public STUN discovery should be enabled for WebRTC ICE gathering.
    /// Automatically disables external STUN when `AFTERTALK_WEBRTC_DISABLE_STUN=1` or when
    /// every configured relay is a loopback address (`127.0.0.1`, `localhost`, `::1`).
    public static func shouldEnableSTUN(forRelays relays: [String]) -> Bool {
        if ProcessInfo.processInfo.environment["AFTERTALK_WEBRTC_DISABLE_STUN"] == "1" {
            return false
        }
        guard !relays.isEmpty else { return true }
        let allLoopback = relays.allSatisfy { urlStr in
            guard let host = URL(string: urlStr)?.host?.lowercased() else { return false }
            return host == "127.0.0.1" || host == "localhost" || host == "::1"
        }
        return !allLoopback
    }
}

// MARK: - Wire Signaling Payload

/// JSON payload published inside NIP-01 kind `20000` ephemeral events on the
/// daemon's `aftertalk.admin.v1:<daemonPeerID>` topic.
///
/// Version 2 adds an Ed25519 signature (RFC 8032) by `from_peer_id` over
/// `"aftertalk-admin-signal-v2" LF kind LF session_id LF from LF to LF offer_sha256 LF sdp`.
/// The SDP carries the DTLS certificate fingerprint, so a valid signature means that the DTLS
/// channel ends at the owner of that key (the idea behind identity assertions in RFC 8827).
public struct P2PAdminSignalMessage: Codable, Sendable {
    /// Signaling version spoken by this build.
    public static let currentVersion = 2
    /// Largest SDP accepted. Real ones are a few kilobytes.
    static let maximumSDPLength = 64 * 1024

    public let v: Int
    /// `"admin_offer"` (client -> daemon) or `"admin_answer"` (daemon -> client).
    public let kind: String
    public let sessionID: String
    public let fromPeerID: String
    public let toPeerID: String
    public let sdp: String
    /// Lowercase hex SHA-256 of the offer SDP that an answer belongs to. Empty in an offer.
    public let offerSHA256: String
    /// Base64 Ed25519 signature by `fromPeerID`.
    public let signature: Data

    enum CodingKeys: String, CodingKey {
        case v
        case kind
        case sessionID = "session_id"
        case fromPeerID = "from_peer_id"
        case toPeerID = "to_peer_id"
        case sdp
        case offerSHA256 = "offer_sha256"
        case signature
    }

    /// Creates a message signed by `identity`.
    ///
    /// - Parameter answeredOfferSDP: The offer that this message answers, or `nil` for an offer.
    public init(
        kind: String,
        sessionID: String,
        identity: NodeIdentity,
        toPeerID: String,
        sdp: String,
        answeredOfferSDP: String? = nil
    ) throws {
        self.v = Self.currentVersion
        self.kind = kind
        self.sessionID = sessionID
        self.fromPeerID = identity.peerID.lowercased()
        self.toPeerID = toPeerID.lowercased()
        self.sdp = sdp
        self.offerSHA256 = answeredOfferSDP.map(AdminChannelBinding.sha256Hex) ?? ""
        self.signature = try identity.sign(Self.signedText(
            kind: kind, sessionID: sessionID, from: fromPeerID, to: self.toPeerID, offerSHA256: offerSHA256, sdp: sdp
        ))
    }

    /// Whether the message is version 2 and signed by the owner of `fromPeerID`.
    public var isAuthentic: Bool {
        // A line break in a field before the SDP would let one signed text be read two ways.
        guard v == Self.currentVersion,
              sdp.utf8.count <= Self.maximumSDPLength,
              ![kind, sessionID, toPeerID, offerSHA256].contains(where: { $0.contains(where: \.isNewline) }),
              let key = Data(p2pHexString: fromPeerID), key.count == 32 else { return false }
        let text = Self.signedText(
            kind: kind, sessionID: sessionID, from: fromPeerID, to: toPeerID, offerSHA256: offerSHA256, sdp: sdp
        )
        return NodeIdentity.verify(signature: signature, for: text, publicKey: key)
    }

    private static func signedText(
        kind: String, sessionID: String, from: String, to: String, offerSHA256: String, sdp: String
    ) -> Data {
        Data(["aftertalk-admin-signal-v2", kind, sessionID, from, to, offerSHA256, sdp].joined(separator: "\n").utf8)
    }
}

// MARK: - Daemon-Side P2P Admin Signaling Server

/// Listens on Nostr WebSocket relays for incoming WebRTC `"admin"` DataChannel
/// offers addressed to this daemon's Ed25519 peer ID, completes ICE + DTLS-SCTP
/// handshakes via `WebRTCDataChannelTransport`, and dispatches each live `"admin"`
/// channel through `LocalAdminControlServer.runAdminSession`.
public actor P2PAdminSignalingServer {
    private let dispatcher: RemoteAdminDispatcher
    private let daemonIdentity: NodeIdentity
    private let relayURLs: [String]
    private let enableSTUN: Bool
    private let onOpenTunnelChannel: LocalAdminControlServer.TunnelOpenHandler?

    private var relayPool: NostrRelayPool?
    private var eventLoopTask: Task<Void, Never>?
    /// IDs of recent offers, oldest first. Relays deliver the same event more than once.
    private var handledSessions: [String] = []
    private var activeTransports: [String: WebRTCDataChannelTransport] = [:]
    private var sessionTasks: [String: Task<Void, Never>] = [:]
    /// Sessions whose offer came from a key that is not authorised, so it can only pair.
    private var unauthorizedSessions: Set<String> = []
    private var isStopped = false

    /// Most concurrent WebRTC sessions. Each one gathers ICE candidates and holds sockets.
    private static let maximumSessions = 32
    /// Most of those that keys without authorization may use. Anyone can sign an offer with a
    /// fresh key, so these must not take the slots of paired admins.
    private static let maximumUnauthorizedSessions = 4

    public init(
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        relayURLs: [String],
        enableSTUN: Bool? = nil,
        onOpenTunnelChannel: LocalAdminControlServer.TunnelOpenHandler? = nil
    ) {
        self.dispatcher = dispatcher
        self.daemonIdentity = daemonIdentity
        self.relayURLs = relayURLs.isEmpty ? TrysteroTopics.defaultRelays : relayURLs
        self.enableSTUN = enableSTUN ?? P2PAdminSignalingConfig.shouldEnableSTUN(forRelays: self.relayURLs)
        self.onOpenTunnelChannel = onOpenTunnelChannel
    }

    /// Connects to configured Nostr relay(s) and subscribes to this daemon's admin topic.
    public func start() async {
        guard relayPool == nil, !isStopped else { return }
        let pool = NostrRelayPool(relayURLs: relayURLs)
        self.relayPool = pool
        await pool.start()
        let topic = P2PAdminSignalingConfig.topicTag(daemonPeerIDHex: daemonIdentity.peerID)
        await pool.subscribe(topicTag: topic, since: Int64(Date().timeIntervalSince1970) - 10)
        p2pAdminLogger.info("P2P admin signaling listening on \(relayURLs.joined(separator: ", ")) (topic \(topic.prefix(12)))")

        let myPeerHex = daemonIdentity.peerID.lowercased()
        eventLoopTask = Task { [weak self] in
            for await ev in pool.events {
                guard !Task.isCancelled else { break }
                guard ev.topicTag == topic else { continue }
                guard let data = ev.content.data(using: .utf8),
                      let msg = try? JSONDecoder().decode(P2PAdminSignalMessage.self, from: data),
                      msg.kind == "admin_offer",
                      msg.toPeerID.lowercased() == myPeerHex,
                      msg.isAuthentic else {
                    continue
                }
                await self?.handleIncomingOffer(msg, topic: topic)
            }
        }
    }

    /// Cleanly closes the Nostr relay pool and every active WebRTC DataChannel transport
    /// so libdatachannel releases all native C handles before process exit.
    public func stop() async {
        isStopped = true
        eventLoopTask?.cancel()
        eventLoopTask = nil
        for (_, task) in sessionTasks {
            task.cancel()
        }
        sessionTasks.removeAll()
        let transports = Array(activeTransports.values)
        activeTransports.removeAll()
        for rtc in transports {
            await rtc.close()
        }
        if let pool = relayPool {
            await pool.stop()
            relayPool = nil
        }
    }

    private func handleIncomingOffer(_ offer: P2PAdminSignalMessage, topic: String) async {
        guard !isStopped, !handledSessions.contains(offer.sessionID) else { return }
        handledSessions.append(offer.sessionID)
        if handledSessions.count > 1024 {
            handledSessions.removeFirst()
        }

        // The signature proves that the sender holds this key, so its role can be looked up.
        // An unknown key is only useful for pairing, which needs an open invite.
        let isAuthorized = await dispatcher.roleForPeer(offer.fromPeerID) != nil
        if !isAuthorized {
            guard await dispatcher.hasPendingInvite() else {
                p2pAdminLogger.info("Ignored a WebRTC offer from an unknown key: no invite is open.")
                return
            }
        }
        guard !isStopped,
              activeTransports.count < Self.maximumSessions,
              isAuthorized || unauthorizedSessions.count < Self.maximumUnauthorizedSessions else {
            p2pAdminLogger.warning("Ignored a WebRTC offer: too many admin connections are open.")
            return
        }
        if !isAuthorized { unauthorizedSessions.insert(offer.sessionID) }

        let rtc = WebRTCDataChannelTransport(
            localPeerID: daemonIdentity.peerID,
            remotePeerID: offer.fromPeerID,
            sessionNonce: offer.sessionID,
            enableSTUN: enableSTUN
        )
        activeTransports[offer.sessionID] = rtc

        let disp = dispatcher
        let identity = daemonIdentity
        let openHandler = onOpenTunnelChannel
        let pool = relayPool
        let sessionID = offer.sessionID

        let task = Task { [weak self] in
            defer {
                Task { [weak self] in
                    await self?.finishSession(sessionID: sessionID, rtc: rtc)
                }
            }
            do {
                let answerSDP = try await rtc.acceptOfferAndCreateAnswerSDP(offer.sdp, gatherTimeoutMs: 2500)
                let reply = try P2PAdminSignalMessage(
                    kind: "admin_answer",
                    sessionID: sessionID,
                    identity: identity,
                    toPeerID: offer.fromPeerID,
                    sdp: answerSDP,
                    answeredOfferSDP: offer.sdp
                )
                let encoded = try JSONEncoder().encode(reply)
                if let jsonStr = String(data: encoded, encoding: .utf8), let pool {
                    try await pool.publish(topicTag: topic, content: jsonStr, ephemeral: true)
                }
                p2pAdminLogger.info("Published WebRTC admin_answer for session \(sessionID.prefix(8))")

                let adapter = PeerAdminChannelAdapter(link: rtc)
                await LocalAdminControlServer.runAdminSession(
                    transport: adapter,
                    dispatcher: disp,
                    daemonIdentity: identity,
                    channelBinding: AdminChannelBinding.webRTC(offerSDP: offer.sdp, answerSDP: answerSDP),
                    requiredClientKeyHex: offer.fromPeerID,
                    // Includes the time that ICE needs to connect.
                    handshakeTimeout: .seconds(45),
                    onOpenTunnelChannel: openHandler
                )
            } catch {
                p2pAdminLogger.warning("P2P admin session \(sessionID.prefix(8)) failed: \(error.localizedDescription)")
                await rtc.close()
            }
        }
        sessionTasks[sessionID] = task
    }

    private func finishSession(sessionID: String, rtc: WebRTCDataChannelTransport) async {
        activeTransports.removeValue(forKey: sessionID)
        sessionTasks.removeValue(forKey: sessionID)
        unauthorizedSessions.remove(sessionID)
        await rtc.close()
    }
}

// MARK: - Client-Side P2P Admin Signaling Connector

/// Connects a native client (`aft daemon remote`, `aft mcp --remote`, or `AfterTalkGUI`)
/// to a remote headless daemon over real Nostr NIP-01 signaling and an ordered/reliable
/// WebRTC DTLS-SCTP `"admin"` DataChannel.
public enum P2PAdminSignalingClient {

    /// Pairs with a remote daemon over real P2P WebRTC + Nostr using a single-use
    /// `aftadmin1...` key (or `aftertalk://admin/...` URI).
    public static func connectWithPairingKey(
        adminKey: String,
        clientIdentity: NodeIdentity,
        clientLabel: String = "CLI Client",
        relayURLs: [String]? = nil,
        timeoutSeconds: Double = 20
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        let parsed = try AdminPairingKey.parse(adminKey)
        return try await connectOverWebRTC(
            daemonPublicKey: parsed.daemonPublicKeyBytes,
            credential: .pairingKey(parsed, clientLabel: clientLabel),
            clientIdentity: clientIdentity,
            relayURLs: relayURLs ?? P2PAdminSignalingConfig.resolveRelays(),
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Reconnects to a paired remote daemon over real P2P WebRTC + Nostr using
    /// mutual Ed25519 authentication (zero pairing key required).
    public static func connectAuthenticated(
        daemonPeerID: String,
        clientIdentity: NodeIdentity,
        relayURLs: [String]? = nil,
        timeoutSeconds: Double = 20
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        guard let daemonPub = LocalAdminControlClientConnector.resolvePeerPubKey(daemonPeerID) else {
            throw DaemonError.invalidArgument("Invalid daemon peer ID '\(daemonPeerID)'.")
        }
        return try await connectOverWebRTC(
            daemonPublicKey: daemonPub,
            credential: .pairedIdentity,
            clientIdentity: clientIdentity,
            relayURLs: relayURLs ?? P2PAdminSignalingConfig.resolveRelays(),
            timeoutSeconds: timeoutSeconds
        )
    }

    private static func connectOverWebRTC(
        daemonPublicKey: Data,
        credential: AdminClientHandshake.Credential,
        clientIdentity: NodeIdentity,
        relayURLs: [String],
        timeoutSeconds: Double
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        let daemonPeerIDHex = daemonPublicKey.p2pHexString
        let effectiveRelays = relayURLs.isEmpty ? TrysteroTopics.defaultRelays : relayURLs
        let enableSTUN = P2PAdminSignalingConfig.shouldEnableSTUN(forRelays: effectiveRelays)
        let topic = P2PAdminSignalingConfig.topicTag(daemonPeerIDHex: daemonPeerIDHex)
        let sessionID = UUID().uuidString.lowercased()

        let pool = NostrRelayPool(relayURLs: effectiveRelays)
        await pool.start()
        let connectedCount = await pool.connectedRelayCount()
        guard connectedCount > 0 else {
            await pool.stop()
            throw DaemonError.operationFailed("Could not connect to any Nostr relay (\(effectiveRelays.joined(separator: ", "))).")
        }
        await pool.subscribe(topicTag: topic, since: Int64(Date().timeIntervalSince1970) - 5)

        let rtc = WebRTCDataChannelTransport(
            localPeerID: clientIdentity.peerID,
            remotePeerID: daemonPeerIDHex,
            sessionNonce: sessionID,
            enableSTUN: enableSTUN
        )

        do {
            let offerSDP = try await rtc.createOfferSDP(gatherTimeoutMs: 2500, includeAdminChannel: true)
            let offerMsg = try P2PAdminSignalMessage(
                kind: "admin_offer",
                sessionID: sessionID,
                identity: clientIdentity,
                toPeerID: daemonPeerIDHex,
                sdp: offerSDP
            )
            let offerData = try JSONEncoder().encode(offerMsg)
            guard let offerJSON = String(data: offerData, encoding: .utf8) else {
                throw DaemonError.operationFailed("Failed to encode WebRTC offer JSON.")
            }

            // Wait for matching admin_answer while publishing offer (with one retry after 2s)
            let myPeerHex = clientIdentity.peerID.lowercased()
            let offerHash = AdminChannelBinding.sha256Hex(offerSDP)
            try await pool.publish(topicTag: topic, content: offerJSON, ephemeral: true)

            let answerSDP: String = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    for await ev in pool.events {
                        guard ev.topicTag == topic else { continue }
                        guard let data = ev.content.data(using: .utf8),
                              let msg = try? JSONDecoder().decode(P2PAdminSignalMessage.self, from: data),
                              msg.kind == "admin_answer",
                              msg.sessionID == sessionID,
                              msg.toPeerID.lowercased() == myPeerHex else {
                            continue
                        }
                        // Anyone can post an answer to this topic. Only one signed by the
                        // daemon's own key, for this offer, names the daemon's DTLS
                        // certificate. Others are skipped, so that a forged answer cannot
                        // end the attempt before the real one arrives.
                        guard msg.fromPeerID.lowercased() == daemonPeerIDHex,
                              msg.offerSHA256 == offerHash,
                              msg.isAuthentic else {
                            p2pAdminLogger.warning("Ignored a WebRTC answer that the daemon did not sign. The daemon may run an older AfterTalk version, or someone is interfering.")
                            continue
                        }
                        return msg.sdp
                    }
                    throw DaemonError.operationFailed("Nostr signaling stream ended before receiving WebRTC answer.")
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(max(3.0, timeoutSeconds)))
                    throw DaemonError.operationFailed("Timed out waiting for a signed WebRTC answer from the remote daemon over Nostr. Check that the daemon is running, is up to date, and still has this key or invite.")
                }
                guard let first = try await group.next() else {
                    throw DaemonError.operationFailed("Timed out waiting for WebRTC answer.")
                }
                group.cancelAll()
                return first
            }

            try await rtc.applyAnswerSDP(answerSDP)

            // Wait for the ordered/reliable "admin" DataChannel to open over DTLS-SCTP
            let deadline = Date().addingTimeInterval(max(5.0, timeoutSeconds))
            while !(await rtc.isAdminChannelOpen()) {
                if Date() >= deadline {
                    throw DaemonError.operationFailed("Timed out waiting for WebRTC \"admin\" DataChannel to open.")
                }
                try await Task.sleep(for: .milliseconds(30))
            }

            // Signaling is complete — stop Nostr relay pool now that WebRTC DTLS-SCTP is live.
            await pool.stop()

            let binding = AdminChannelBinding.webRTC(offerSDP: offerSDP, answerSDP: answerSDP)
            return try await AdminClientHandshake.establish(
                over: PeerAdminChannelAdapter(link: rtc),
                clientIdentity: clientIdentity,
                daemonPublicKey: daemonPublicKey,
                credential: credential,
                isExpectedBinding: { $0 == binding }
            )
        } catch {
            await pool.stop()
            await rtc.close()
            throw error
        }
    }
}

#endif
