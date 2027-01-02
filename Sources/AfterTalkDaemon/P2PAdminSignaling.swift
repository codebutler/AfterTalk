// P2PAdminSignaling.swift
// AfterTalkDaemon
//
// Real end-to-end P2P WebRTC `"admin"` DataChannel signaling over Nostr NIP-01
// WebSocket relays (`NostrRelayPool`) for headless remote daemon management
// (Issue #409):
// - Deterministic daemon admin topic:
//     `SHA-256("aftertalk.admin.v2:" + daemonPeerIDHex.lowercased())`
// - The daemon publishes its key card (docs/P2P_PROTOCOL.md section 3.2.1), and the client, which
//   knows the daemon's ID, looks it up there.
// - Ephemeral NIP-01 kind 20000 SDP offer/answer exchange (``AdminSignal``) between native `WebRTCDataChannelTransport` (libdatachannel)
//   and either another native `aft` / AfterTalk app OR Browser `/admin/`
//   (`RTCPeerConnection` in Chromium/Firefox/Safari).
// - Once the DTLS 1.2 + SCTP ordered/reliable `"admin"` DataChannel opens,
//   runs the exact same Plane 1 CBOR (`0x01`) + Plane 2 Binary Tunnel (`0x02`)
//   session (`LocalAdminControlServer.runAdminSession`) as local/WSS transports.
//   Nostr relays never see `oneTimeSecret`, credentials, or control payloads.
//
// A relay, or anyone who posts to the topic, can replace, withhold and repeat events. Offers and
// answers are therefore signed and sealed (`SignedMessage`, `SealedMessage`), the answer is tied to
// one offer, and a repeated offer is ignored. What protects the session itself is the admin handshake
// (AdminHandshake.swift), which encrypts everything inside the data channel.

#if !os(WASI)

import Foundation
import Crypto
import HybridCrypto
import Logging
import NIOConcurrencyHelpers
public import AppleTalkP2P

private let p2pAdminLogger = Logger(label: "com.codebutler.aftertalk.daemon.p2p-admin")

// MARK: - Signaling Topic & Relay Configuration

/// Deterministic topic and relay helpers shared by ``P2PAdminSignalingServer``
/// and ``P2PAdminSignalingClient`` (matching `scripts/wasm/admin/admin-webrtc.mjs`).
public enum P2PAdminSignalingConfig {
    /// Computes the Nostr `#t` topic tag for a daemon's peer ID (hex).
    public static func topicTag(daemonPeerIDHex: String) -> String {
        TrysteroTopics.topicHash("aftertalk.admin.v2:\(daemonPeerIDHex.lowercased())")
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

/// A WebRTC offer or answer for the `"admin"` channel (`docs/P2P_PROTOCOL.md` §10.2), as JSON in a
/// signed message that is sealed to its recipient.
struct AdminSignal: Codable, Sendable {
    /// Signaling version spoken by this build.
    static let currentVersion = 3
    /// Purpose of the signature and of the encryption.
    static let label = "aftertalk.admin-signal.v2"
    /// Largest SDP accepted. Real ones are a few kilobytes.
    private static let maximumSDPLength = 64 * 1024

    /// Which way the signal goes.
    enum Kind: String, Codable {
        /// Client to daemon, with the client's keys: the daemon may not know them yet.
        case offer = "admin_offer"
        /// Daemon to client.
        case answer = "admin_answer"
    }

    let version: Int
    let kind: Kind
    let sdp: String
    /// Answer: the hash of the offer that it belongs to.
    let offerHash: Data?
    /// Offer of a client that has not paired yet:
    /// ``AdminPairingAuthority/offerProof(secretHash:clientID:daemonID:sdp:)``. Without it the daemon
    /// spends no session on a stranger, who could otherwise keep real clients out.
    let inviteProof: Data?
    /// Unix time in seconds.
    let timestamp: Int64

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case sdp
        case offerHash = "offer_hash"
        case inviteProof = "invite_proof"
        case timestamp
    }

    init(kind: Kind, sdp: String, offerHash: Data? = nil, inviteProof: Data? = nil, now: Date = Date()) {
        version = Self.currentVersion
        self.kind = kind
        self.sdp = sdp
        self.offerHash = offerHash
        self.inviteProof = inviteProof
        timestamp = Int64(now.timeIntervalSince1970)
    }

    /// Signs and seals the message. The hash names it: SHA-256 of the bytes that were signed.
    func content(from identity: NodeIdentity, to recipient: NodePublicKeys) throws -> (content: String, hash: Data) {
        let (frame, signedBytes) = try SignedMessage.sign(
            JSONEncoder().encode(self), label: Self.label, sender: identity.keys, recipientID: recipient.id,
            includesKeys: kind == .offer
        )
        let sealed = try SealedMessage.seal(frame, label: Self.label, to: recipient)
        return (sealed.base64EncodedString(), Data(SHA256.hash(data: signedBytes)))
    }

    /// Opens a message to `recipient` and checks its signature and age.
    ///
    /// - Parameter sender: The keys that the sender must have; nil to accept anybody.
    static func open(
        _ content: String, recipient: NodeIdentity, sender: NodePublicKeys? = nil, now: Date = Date()
    ) -> (signal: AdminSignal, sender: NodePublicKeys, hash: Data)? {
        guard let sealed = Data(base64Encoded: content),
              let frame = SealedMessage.open(sealed, label: label, recipient: recipient.keys),
              let verified = SignedMessage(frame)?.verify(
                  label: label, recipientID: recipient.keys.publicKeys.id, senderKeys: sender
              ),
              let signal = try? JSONDecoder().decode(Self.self, from: verified.payload),
              signal.version == currentVersion, signal.sdp.utf8.count <= maximumSDPLength,
              P2PClock.isAcceptable(signal.timestamp, now: now) else { return nil }
        return (signal, verified.senderKeys, Data(SHA256.hash(data: verified.signedBytes)))
    }
}

/// Remembers offers until they are too old to be accepted, so that a repeated one does not take up a
/// session. Only offers of paired clients and of those with an invite get here.
struct AdminOfferLog {
    /// An offer may be dated in the future by the tolerance and is accepted for as long after that.
    private static let lifetime: Duration = .seconds(2 * P2PClock.toleranceSeconds + 1)

    private var expiries: [Data: ContinuousClock.Instant] = [:]

    /// Records an offer. Returns false if it was recorded before.
    mutating func record(_ hash: Data, now: ContinuousClock.Instant = .now) -> Bool {
        expiries = expiries.filter { $0.value > now }
        guard expiries[hash] == nil else { return false }
        expiries[hash] = now + Self.lifetime
        return true
    }
}

// MARK: - Connecting to the Relays Only While Someone May Manage This Computer

/// Runs a ``P2PAdminSignalingServer`` while a computer may manage this one or has an open invite to it.
///
/// The relays see the address of every computer that connects to them, so a daemon that nobody can sign in
/// to stays away from them.
public actor P2PAdminListener {
    private let dispatcher: RemoteAdminDispatcher
    private let makeServer: @Sendable () -> P2PAdminSignalingServer
    private let ignoresAllowP2P: Bool
    private let checkInterval: Duration
    private var server: P2PAdminSignalingServer?
    private var checks: Task<Void, Never>?
    private var isStopped = false

    /// - Parameters:
    ///   - ignoresAllowP2P: The owner named `relayURLs` for this run, which goes before `allow_p2p` in `daemon.json`.
    ///   - checkInterval: `aft daemon invite` and `aft daemon keys revoke` run in another process
    ///     and only change `daemon.json`, so this is how long they take to have an effect.
    public init(
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        relayURLs: [String],
        ignoresAllowP2P: Bool = false,
        checkInterval: Duration = .seconds(2),
        onOpenTunnelChannel: LocalAdminControlServer.TunnelOpenHandler? = nil
    ) {
        self.dispatcher = dispatcher
        self.ignoresAllowP2P = ignoresAllowP2P
        self.checkInterval = checkInterval
        makeServer = {
            P2PAdminSignalingServer(
                dispatcher: dispatcher, daemonIdentity: daemonIdentity, relayURLs: relayURLs,
                onOpenTunnelChannel: onOpenTunnelChannel
            )
        }
    }

    /// Whether it uses the relays now.
    public var isListening: Bool { server != nil }

    /// Connects at once if someone may manage this computer, and otherwise as soon as someone may.
    public func start() async {
        guard checks == nil, !isStopped else { return }
        let interval = checkInterval
        checks = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.update()
            }
        }
        await update()
    }

    public func stop() async {
        isStopped = true
        checks?.cancel()
        checks = nil
        let old = server
        server = nil
        await old?.stop()
    }

    private func update() async {
        let isNeeded = await dispatcher.needsRelays(ignoringAllowP2P: ignoresAllowP2P)
        guard !isStopped, isNeeded != (server != nil) else { return }
        if isNeeded {
            let new = makeServer()
            server = new
            await new.start()
        } else {
            let old = server
            server = nil
            await old?.stop()
        }
    }
}

// MARK: - Daemon-Side P2P Admin Signaling Server

/// Listens on Nostr WebSocket relays for incoming WebRTC `"admin"` DataChannel
/// offers addressed to this daemon's peer ID, completes ICE + DTLS-SCTP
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
    private var keyCardTask: Task<Void, Never>?
    private var offers = AdminOfferLog()
    private var activeTransports: [String: WebRTCDataChannelTransport] = [:]
    /// The client of each of them, with its role if it has one yet.
    private var sessionClients: [String: (peerID: String, role: AdminRole)] = [:]
    private var sessionTasks: [String: Task<Void, Never>] = [:]
    private var isStopped = false

    /// Most concurrent WebRTC sessions. Each one gathers ICE candidates and holds sockets.
    private static let maximumSessions = 32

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
        // `stop()` may have run meanwhile.
        guard !isStopped else {
            await pool.stop()
            return
        }
        p2pAdminLogger.info("P2P admin signaling listening on \(relayURLs.joined(separator: ", ")) (topic \(topic.prefix(12)))")

        let identity = daemonIdentity
        eventLoopTask = Task { [weak self] in
            for await event in pool.events {
                guard !Task.isCancelled else { break }
                guard event.topicTag == topic,
                      let (offer, sender, hash) = AdminSignal.open(event.content, recipient: identity),
                      offer.kind == .offer else { continue }
                await self?.handleIncomingOffer(offer, from: sender, hash: hash, topic: topic)
            }
        }
        // Clients know only the daemon's ID and look up its keys on the relays.
        keyCardTask = Task {
            var schedule = KeyCardSchedule()
            while !Task.isCancelled {
                if schedule.isDue(connectedRelays: await pool.connectedRelayCount()) {
                    do {
                        try await pool.publishKeyCard(of: identity)
                    } catch {
                        p2pAdminLogger.warning("Failed to publish the daemon's keys: \(error.localizedDescription)")
                    }
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// Cleanly closes the Nostr relay pool and every active WebRTC DataChannel transport
    /// so libdatachannel releases all native C handles before process exit.
    public func stop() async {
        isStopped = true
        eventLoopTask?.cancel()
        eventLoopTask = nil
        keyCardTask?.cancel()
        keyCardTask = nil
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

    private func handleIncomingOffer(
        _ offer: AdminSignal, from sender: NodePublicKeys, hash: Data, topic: String
    ) async {
        // The signature proves that the sender holds these keys, so its role can be looked up. Anyone
        // can make up keys, so an unknown client has to show that it has an invite. A known client that
        // pairs again gets the role of the invite.
        var role = await dispatcher.roleForPeer(sender.peerID)
        if let proof = offer.inviteProof, let invited = await dispatcher.roleOfInvite(
            proof, clientID: sender.id, daemonID: daemonIdentity.keys.publicKeys.id, sdp: offer.sdp
        ) {
            role = invited
        }
        guard let role else {
            p2pAdminLogger.info("Ignored a WebRTC offer from an unknown client without an open invite.")
            return
        }
        guard !isStopped, AdminSessionLimit.admits(
            peerID: sender.peerID, role: role, open: Array(sessionClients.values), maximum: Self.maximumSessions
        ) else {
            p2pAdminLogger.warning("Ignored a WebRTC offer: too many admin connections are open.")
            return
        }
        guard offers.record(hash) else { return }
        let sessionID = hash.p2pHexString

        let rtc = WebRTCDataChannelTransport(
            localPeerID: daemonIdentity.peerID,
            remotePeerID: sender.peerID,
            sessionNonce: sessionID,
            enableSTUN: enableSTUN
        )
        activeTransports[sessionID] = rtc
        sessionClients[sessionID] = (sender.peerID, role)

        let disp = dispatcher
        let identity = daemonIdentity
        let openHandler = onOpenTunnelChannel
        let pool = relayPool

        let task = Task { [weak self] in
            defer {
                Task { [weak self] in
                    await self?.finishSession(sessionID: sessionID, rtc: rtc)
                }
            }
            do {
                let answerSDP = try await rtc.acceptOfferAndCreateAnswerSDP(offer.sdp, gatherTimeoutMs: 2500)
                let answer = AdminSignal(kind: .answer, sdp: answerSDP, offerHash: hash)
                try await pool?.publish(
                    topicTag: topic, content: answer.content(from: identity, to: sender).content, ephemeral: true
                )
                p2pAdminLogger.info("Published WebRTC admin_answer for session \(sessionID.prefix(8))")

                let adapter = PeerAdminChannelAdapter(link: rtc)
                await LocalAdminControlServer.runAdminSession(
                    transport: adapter,
                    dispatcher: disp,
                    daemonIdentity: identity,
                    requiredClientID: sender.peerID,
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
        sessionClients.removeValue(forKey: sessionID)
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
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        let parsed = try AdminPairingKey.parse(adminKey)
        return try await connectOverWebRTC(
            daemonID: parsed.daemonID,
            credential: .pairingKey(parsed, clientLabel: clientLabel),
            clientIdentity: clientIdentity,
            relayURLs: relayURLs ?? P2PAdminSignalingConfig.resolveRelays(),
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Reconnects to a paired remote daemon over real P2P WebRTC + Nostr using
    /// the keys that both sides know (no pairing key required).
    public static func connectAuthenticated(
        daemonPeerID: String,
        clientIdentity: NodeIdentity,
        relayURLs: [String]? = nil,
        timeoutSeconds: Double = 20
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        return try await connectOverWebRTC(
            daemonID: LocalAdminControlClientConnector.resolveDaemonID(daemonPeerID),
            credential: .pairedIdentity,
            clientIdentity: clientIdentity,
            relayURLs: relayURLs ?? P2PAdminSignalingConfig.resolveRelays(),
            timeoutSeconds: timeoutSeconds
        )
    }

    private static func connectOverWebRTC(
        daemonID: Data,
        credential: AdminClientHandshake.Credential,
        clientIdentity: NodeIdentity,
        relayURLs: [String],
        timeoutSeconds: Double
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        let daemonPeerIDHex = daemonID.p2pHexString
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
        let keyCardTopic = TrysteroTopics.keyCardTag(for: daemonPeerIDHex)
        // The daemon's clock may be behind this one. The offer hash sorts out answers to earlier attempts.
        await pool.subscribe(topicTag: topic, since: Int64(Date().timeIntervalSince1970) - 300)
        await pool.subscribe(topicTag: keyCardTopic, since: nil)

        let rtc = WebRTCDataChannelTransport(
            localPeerID: clientIdentity.peerID,
            remotePeerID: daemonPeerIDHex,
            sessionNonce: sessionID,
            enableSTUN: enableSTUN
        )

        do {
            let offerSDP = try await rtc.createOfferSDP(gatherTimeoutMs: 2500, includeAdminChannel: true)

            var inviteProof: Data?
            if case .pairingKey(let key, _) = credential {
                inviteProof = AdminPairingAuthority.offerProof(
                    secretHash: Data(SHA256.hash(data: key.oneTimeSecret)),
                    clientID: clientIdentity.keys.publicKeys.id, daemonID: daemonID, sdp: offerSDP
                )
            }

            let answerSDP = try await exchangeOffer(
                offerSDP, inviteProof: inviteProof, over: pool, topic: topic, keyCardTopic: keyCardTopic,
                daemonID: daemonID, clientIdentity: clientIdentity, timeoutSeconds: timeoutSeconds
            )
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

            return try await AdminClientHandshake.establish(
                over: PeerAdminChannelAdapter(link: rtc),
                clientIdentity: clientIdentity,
                daemonID: daemonID,
                credential: credential
            )
        } catch {
            await pool.stop()
            await rtc.close()
            throw error
        }
    }

    /// Sends the daemon the WebRTC offer over the relays and waits for its answer.
    ///
    /// - Returns: The SDP of the daemon's signed answer.
    private static func exchangeOffer(
        _ offerSDP: String,
        inviteProof: Data?,
        over pool: NostrRelayPool,
        topic: String,
        keyCardTopic: String,
        daemonID: Data,
        clientIdentity: NodeIdentity,
        timeoutSeconds: Double
    ) async throws -> String {
        let hasDaemonKeys = NIOLockedValueBox(false)
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                var daemon: NodePublicKeys?
                var offerHash: Data?
                for await event in pool.events {
                    // 1. The daemon's keys, which belong to its ID or are ignored. Then the offer
                    //    can be sealed to them.
                    guard let known = daemon else {
                        guard event.topicTag == keyCardTopic,
                              let keys = KeyCard.open(event.content, id: daemonID) else { continue }
                        daemon = keys
                        hasDaemonKeys.withLockedValue { $0 = true }
                        let offer = try AdminSignal(kind: .offer, sdp: offerSDP, inviteProof: inviteProof)
                            .content(from: clientIdentity, to: keys)
                        offerHash = offer.hash
                        try await pool.publish(topicTag: topic, content: offer.content, ephemeral: true)
                        continue
                    }
                    // 2. The answer. Anyone can post to this topic, so whatever the daemon did not
                    //    sign for this offer is skipped: it must not end the attempt before the
                    //    real answer arrives.
                    guard event.topicTag == topic,
                          let (answer, _, _) = AdminSignal.open(event.content, recipient: clientIdentity, sender: known),
                          answer.kind == .answer, answer.offerHash == offerHash else { continue }
                    return answer.sdp
                }
                throw DaemonError.operationFailed("Nostr signaling stream ended before receiving WebRTC answer.")
            }
            group.addTask {
                try await Task.sleep(for: .seconds(max(3.0, timeoutSeconds)))
                guard hasDaemonKeys.withLockedValue({ $0 }) else {
                    throw DaemonError.operationFailed("The remote daemon's keys are not on the relays. Check that the daemon is running, is up to date, and uses the same relays.")
                }
                throw DaemonError.operationFailed("Timed out waiting for a signed WebRTC answer from the remote daemon over Nostr. Check that the daemon is running, is up to date, and still has this key or invite.")
            }
            guard let first = try await group.next() else {
                throw DaemonError.operationFailed("Timed out waiting for WebRTC answer.")
            }
            group.cancelAll()
            return first
        }
    }
}

#endif
