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
public struct P2PAdminSignalMessage: Codable, Sendable {
    public let v: Int
    /// `"admin_offer"` (client -> daemon) or `"admin_answer"` (daemon -> client).
    public let kind: String
    public let sessionID: String
    public let fromPeerID: String
    public let toPeerID: String
    public let sdp: String

    enum CodingKeys: String, CodingKey {
        case v
        case kind
        case sessionID = "session_id"
        case fromPeerID = "from_peer_id"
        case toPeerID = "to_peer_id"
        case sdp
    }

    public init(
        kind: String,
        sessionID: String,
        fromPeerID: String,
        toPeerID: String,
        sdp: String
    ) {
        self.v = 1
        self.kind = kind
        self.sessionID = sessionID
        self.fromPeerID = fromPeerID.lowercased()
        self.toPeerID = toPeerID.lowercased()
        self.sdp = sdp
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
    private let onBinaryTunnelFrame: (@Sendable (Data, @escaping @Sendable (Data) async throws -> Void) async -> Void)?

    private var relayPool: NostrRelayPool?
    private var eventLoopTask: Task<Void, Never>?
    private var handledSessions: Set<String> = []
    private var activeTransports: [String: WebRTCDataChannelTransport] = [:]
    private var sessionTasks: [String: Task<Void, Never>] = [:]
    private var isStopped = false

    public init(
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        relayURLs: [String],
        enableSTUN: Bool? = nil,
        onBinaryTunnelFrame: (@Sendable (Data, @escaping @Sendable (Data) async throws -> Void) async -> Void)? = nil
    ) {
        self.dispatcher = dispatcher
        self.daemonIdentity = daemonIdentity
        self.relayURLs = relayURLs.isEmpty ? TrysteroTopics.defaultRelays : relayURLs
        self.enableSTUN = enableSTUN ?? P2PAdminSignalingConfig.shouldEnableSTUN(forRelays: self.relayURLs)
        self.onBinaryTunnelFrame = onBinaryTunnelFrame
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
                      msg.v == 1,
                      msg.kind == "admin_offer",
                      msg.toPeerID.lowercased() == myPeerHex else {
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
        handledSessions.insert(offer.sessionID)
        if handledSessions.count > 256 {
            handledSessions.removeFirst()
        }

        let rtc = WebRTCDataChannelTransport(
            localPeerID: daemonIdentity.peerID,
            remotePeerID: offer.fromPeerID,
            sessionNonce: offer.sessionID,
            enableSTUN: enableSTUN
        )
        activeTransports[offer.sessionID] = rtc

        let disp = dispatcher
        let identity = daemonIdentity
        let tunnelHandler = onBinaryTunnelFrame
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
                let reply = P2PAdminSignalMessage(
                    kind: "admin_answer",
                    sessionID: sessionID,
                    fromPeerID: identity.peerID,
                    toPeerID: offer.fromPeerID,
                    sdp: answerSDP
                )
                let encoded = try JSONEncoder().encode(reply)
                if let jsonStr = String(data: encoded, encoding: .utf8), let pool {
                    try await pool.publish(topicTag: topic, content: jsonStr, ephemeral: true)
                }
                p2pAdminLogger.info("Published WebRTC admin_answer for session \(sessionID.prefix(8))")

                let adapter = PeerAdminChannelAdapter(link: rtc)
                await LocalAdminControlServer.handleClientSession(
                    transport: adapter,
                    dispatcher: disp,
                    daemonIdentity: identity,
                    onBinaryTunnelFrame: tunnelHandler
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
        let req = try AdminPairingAuthority.makePairingRequest(
            clientIdentity: clientIdentity,
            clientLabel: clientLabel,
            pairingKey: parsed
        )
        return try await connectOverWebRTC(
            daemonPeerIDHex: parsed.daemonPeerID.lowercased(),
            handshake: .pair(req),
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
        let daemonPeerHex = daemonPub.p2pHexString
        let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        var transcript = Data("aftertalk-admin-auth-v1".utf8)
        transcript.append(clientIdentity.signingPublicKey)
        transcript.append(daemonPub)
        transcript.append(nonce)
        let sig = try clientIdentity.sign(transcript)
        let hs = AdminDirectHandshake.auth(
            clientPeerID: clientIdentity.peerCode,
            clientPublicKeyHex: clientIdentity.peerID,
            nonce: nonce,
            signature: sig
        )
        return try await connectOverWebRTC(
            daemonPeerIDHex: daemonPeerHex,
            handshake: hs,
            clientIdentity: clientIdentity,
            relayURLs: relayURLs ?? P2PAdminSignalingConfig.resolveRelays(),
            timeoutSeconds: timeoutSeconds
        )
    }

    private static func connectOverWebRTC(
        daemonPeerIDHex: String,
        handshake: AdminDirectHandshake,
        clientIdentity: NodeIdentity,
        relayURLs: [String],
        timeoutSeconds: Double
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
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
            let offerMsg = P2PAdminSignalMessage(
                kind: "admin_offer",
                sessionID: sessionID,
                fromPeerID: clientIdentity.peerID,
                toPeerID: daemonPeerIDHex,
                sdp: offerSDP
            )
            let offerData = try JSONEncoder().encode(offerMsg)
            guard let offerJSON = String(data: offerData, encoding: .utf8) else {
                throw DaemonError.operationFailed("Failed to encode WebRTC offer JSON.")
            }

            // Wait for matching admin_answer while publishing offer (with one retry after 2s)
            let myPeerHex = clientIdentity.peerID.lowercased()
            try await pool.publish(topicTag: topic, content: offerJSON, ephemeral: true)

            let answerSDP: String = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    for await ev in pool.events {
                        guard ev.topicTag == topic else { continue }
                        guard let data = ev.content.data(using: .utf8),
                              let msg = try? JSONDecoder().decode(P2PAdminSignalMessage.self, from: data),
                              msg.v == 1,
                              msg.kind == "admin_answer",
                              msg.sessionID == sessionID,
                              msg.toPeerID.lowercased() == myPeerHex else {
                            continue
                        }
                        return msg.sdp
                    }
                    throw DaemonError.operationFailed("Nostr signaling stream ended before receiving WebRTC answer.")
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(max(3.0, timeoutSeconds)))
                    throw DaemonError.operationFailed("Timed out waiting for remote daemon WebRTC answer over Nostr.")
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

            // Perform CBOR AdminDirectHandshake over the DTLS-encrypted "admin" DataChannel
            let rawAdapter = PeerAdminChannelAdapter(link: rtc)
            try await rawAdapter.sendFrame(try CBORCodableEncoder().encode(handshake))

            var iter = rawAdapter.incomingFrames.makeAsyncIterator()
            guard let ackBytes = await iter.next() else {
                await rtc.close()
                throw DaemonError.operationFailed("Remote daemon closed WebRTC admin channel before handshake acknowledgement.")
            }
            let ack = try CBORCodableDecoder().decode(AdminDirectHandshakeAck.self, from: ackBytes)
            if case .rejected(let reason) = ack {
                await rtc.close()
                throw DaemonError.unauthorized(reason)
            }

            // Forward remaining incoming frames from the iterator into a fresh stream for RemoteAdminClient
            let (postStream, postCont) = AsyncStream.makeStream(of: Data.self)
            Task {
                var remaining = iter
                while let frame = await remaining.next() {
                    postCont.yield(frame)
                }
                postCont.finish()
            }
            let postTransport = StreamBackedAdminTransport(
                incomingFrames: postStream,
                send: { data in try await rtc.sendAdmin(data) },
                closeHandler: { await rtc.close() }
            )
            let client = RemoteAdminClient(transport: postTransport)
            await client.start()
            return (client, ack)
        } catch {
            await pool.stop()
            await rtc.close()
            throw error
        }
    }
}

private struct StreamBackedAdminTransport: AdminFrameTransport, Sendable {
    let incomingFrames: AsyncStream<Data>
    let send: @Sendable (Data) async throws -> Void
    let closeHandler: @Sendable () async -> Void

    func sendFrame(_ data: Data) async throws {
        try await send(data)
    }

    func close() async {
        await closeHandler()
    }
}

#endif
