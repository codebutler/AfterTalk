// AdminHandshake.swift
// AfterTalkDaemon
//
// Mutually authenticated opening handshake (version 2) of every remote admin channel: the local
// TCP control socket, LAN `ws://` / `wss://`, and the WebRTC `"admin"` DataChannel.
//
// This is AfterTalk's own protocol (docs/P2P_PROTOCOL.md, "Remote admin handshake"). Each frame
// is one RFC 8949 CBOR value:
//
//   1. client -> daemon  AdminHandshakeHello      client key, client nonce
//   2. daemon -> client  AdminHandshakeChallenge  daemon key, daemon nonce, channel binding,
//                                                 Ed25519 signature by the daemon key
//   3. client -> daemon  AdminDirectHandshake     `.pair` or `.auth`, bound to 1 and 2
//   4. daemon -> client  AdminDirectHandshakeAck
//
// The client already knows the daemon's Ed25519 key, from the pairing key or from an earlier
// pairing. It sends no credential before step 2 has proved that the daemon holds that key and
// sees the same channel. There is no fallback to the older unsigned exchange, because an
// attacker between the two sides could always ask for it.

#if !os(WASI)

public import Foundation
import AppleTalkP2P
import Crypto

// MARK: - Wire Frames

/// Frame 1 of the admin handshake: the client's Ed25519 key and a fresh nonce.
public struct AdminHandshakeHello: Codable, Equatable, Sendable {
    /// Handshake version spoken by this build.
    public static let currentVersion = 2

    public var version: Int
    /// Lowercase hex of the client's 32-byte Ed25519 public key (RFC 8032).
    public var clientPublicKeyHex: String
    /// 32 random bytes that make the daemon's signature specific to this connection.
    public var clientNonce: Data

    enum CodingKeys: String, CodingKey {
        case version = "handshake_version"
        case clientPublicKeyHex = "client_public_key_hex"
        case clientNonce = "client_nonce"
    }
}

/// Frame 2 of the admin handshake: proof that the daemon owns the key the client expects.
public struct AdminHandshakeChallenge: Codable, Equatable, Sendable {
    public var version: Int
    /// Lowercase hex of the daemon's 32-byte Ed25519 public key.
    public var daemonPublicKeyHex: String
    /// 32 random bytes that make the client's proof usable only once.
    public var daemonNonce: Data
    /// The secure channel as the daemon sees it. See ``AdminChannelBinding``.
    public var channelBinding: String
    /// Ed25519 signature over `"aftertalk-admin-challenge-v2" || transcript`.
    public var signature: Data

    enum CodingKeys: String, CodingKey {
        case version = "handshake_version"
        case daemonPublicKeyHex = "daemon_public_key_hex"
        case daemonNonce = "daemon_nonce"
        case channelBinding = "channel_binding"
        case signature
    }
}

// MARK: - Channel Binding

/// Names the secure channel that a handshake runs over, in the sense of RFC 5056.
///
/// Someone who terminates DTLS or TLS on both sides and forwards the handshake produces two
/// channels with different names, so the signatures that cover the name no longer match.
public enum AdminChannelBinding {
    /// A channel without its own encryption: loopback TCP, `ws://`, or a daemon behind a
    /// reverse proxy that terminates TLS.
    public static let none = "none"

    /// Names a TLS channel by its server certificate, like `tls-server-end-point` in
    /// RFC 5929 section 4.
    public static func tls(certificateSHA256 fingerprint: String) -> String {
        "tls:" + SelfSignedTLSIdentity.normalizeFingerprint(fingerprint).lowercased()
    }

    /// Names a WebRTC channel by both SDP descriptions. Each one carries the DTLS certificate
    /// fingerprint (`a=fingerprint`, RFC 8122 section 5) that the DTLS handshake enforces.
    public static func webRTC(offerSDP: String, answerSDP: String) -> String {
        let text = "aftertalk-admin-webrtc-v2\n\(sha256Hex(offerSDP))\n\(sha256Hex(answerSDP))"
        return "webrtc:" + sha256Hex(text)
    }

    static func sha256Hex(_ text: String) -> String {
        AdminPairingAuthority.sha256Hex(Data(text.utf8))
    }
}

// MARK: - Transcript & Signatures

/// Transcript hash and Ed25519 signatures shared by both sides of the admin handshake.
enum AdminHandshakeCrypto {
    static let nonceLength = 32
    private static let transcriptDomain = Data("aftertalk-admin-handshake-v2".utf8)
    private static let challengeDomain = Data("aftertalk-admin-challenge-v2".utf8)
    private static let authDomain = Data("aftertalk-admin-auth-v2".utf8)

    /// SHA-256 over both keys, both nonces and the channel binding. All fields except the last
    /// have a fixed length, so the concatenation has only one reading.
    static func transcript(
        clientPublicKey: Data,
        daemonPublicKey: Data,
        clientNonce: Data,
        daemonNonce: Data,
        channelBinding: String
    ) -> Data {
        var payload = transcriptDomain
        payload.append(clientPublicKey)
        payload.append(daemonPublicKey)
        payload.append(clientNonce)
        payload.append(daemonNonce)
        payload.append(Data(channelBinding.utf8))
        return Data(SHA256.hash(data: payload))
    }

    /// Message that the daemon signs. The prefix differs from the client's, so neither
    /// signature can be passed off as the other.
    static func challengeMessage(_ transcript: Data) -> Data { challengeDomain + transcript }

    /// Message that an already paired client signs.
    static func authMessage(_ transcript: Data) -> Data { authDomain + transcript }

    static func randomNonce() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }
}

// MARK: - Client Side

/// Runs the client side of the admin handshake over any ``AdminFrameTransport``.
enum AdminClientHandshake {
    /// How the client proves that it may connect.
    enum Credential: Sendable {
        /// Single-use `aftadmin1...` key. The secret itself is never sent.
        case pairingKey(AdminPairingKey, clientLabel: String)
        /// Ed25519 key that an earlier pairing authorised.
        case pairedIdentity
    }

    /// Verifies the daemon, proves the client's credential, and returns a started RPC client.
    ///
    /// - Parameters:
    ///   - daemonPublicKey: The key that the daemon must prove it holds.
    ///   - isExpectedBinding: Whether the daemon's channel binding matches the channel that the
    ///     client sees.
    static func establish(
        over transport: any AdminFrameTransport,
        clientIdentity: NodeIdentity,
        daemonPublicKey: Data,
        credential: Credential,
        timeout: Duration = .seconds(15),
        isExpectedBinding: @Sendable (String) -> Bool
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        let watchdog = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { await transport.close() }
        }
        defer { watchdog.cancel() }

        var frames = transport.incomingFrames.makeAsyncIterator()
        do {
            let hello = AdminHandshakeHello(
                version: AdminHandshakeHello.currentVersion,
                clientPublicKeyHex: clientIdentity.peerID,
                clientNonce: AdminHandshakeCrypto.randomNonce()
            )
            try await transport.sendFrame(try CBORCodableEncoder().encode(hello))

            guard let challengeFrame = await frames.next() else {
                throw DaemonError.operationFailed("The daemon closed the connection before it identified itself.")
            }
            let transcript = try verifyChallenge(
                challengeFrame,
                hello: hello,
                clientIdentity: clientIdentity,
                daemonPublicKey: daemonPublicKey,
                isExpectedBinding: isExpectedBinding
            )

            let proof: AdminDirectHandshake
            switch credential {
            case .pairingKey(let key, let label):
                proof = .pair(try AdminPairingAuthority.makePairingRequest(
                    clientIdentity: clientIdentity,
                    clientLabel: label,
                    pairingKey: key,
                    sessionTranscript: transcript
                ))
            case .pairedIdentity:
                proof = .auth(
                    clientPeerID: clientIdentity.peerCode,
                    clientPublicKeyHex: clientIdentity.peerID,
                    nonce: hello.clientNonce,
                    signature: try clientIdentity.sign(AdminHandshakeCrypto.authMessage(transcript))
                )
            }
            try await transport.sendFrame(try CBORCodableEncoder().encode(proof))

            guard let ackFrame = await frames.next() else {
                throw DaemonError.operationFailed("The daemon closed the connection before it accepted the handshake.")
            }
            let ack = try CBORCodableDecoder().decode(AdminDirectHandshakeAck.self, from: ackFrame)
            if case .rejected(let reason) = ack {
                throw DaemonError.unauthorized(reason)
            }

            // The iterator owns the rest of the stream, so its frames go to the client through
            // a new stream.
            let (rest, continuation) = AsyncStream.makeStream(of: Data.self)
            Task {
                var remaining = frames
                while let frame = await remaining.next() {
                    continuation.yield(frame)
                }
                continuation.finish()
            }
            let client = RemoteAdminClient(transport: StreamBackedAdminTransport(
                incomingFrames: rest,
                send: { try await transport.sendFrame($0) },
                closeHandler: { await transport.close() }
            ))
            await client.start()
            return (client, ack)
        } catch {
            await transport.close()
            throw error
        }
    }

    /// Checks frame 2 and returns the transcript hash that the client's proof must cover.
    private static func verifyChallenge(
        _ frame: Data,
        hello: AdminHandshakeHello,
        clientIdentity: NodeIdentity,
        daemonPublicKey: Data,
        isExpectedBinding: @Sendable (String) -> Bool
    ) throws -> Data {
        guard let challenge = try? CBORCodableDecoder().decode(AdminHandshakeChallenge.self, from: frame),
              challenge.version == AdminHandshakeHello.currentVersion else {
            // A daemon from before version 2 answers the hello with a rejection. The text is
            // not authenticated, so it is not shown.
            throw DaemonError.unauthorized(
                "The daemon does not support the signed admin handshake. Update AfterTalk on the daemon host."
            )
        }
        let transcript = AdminHandshakeCrypto.transcript(
            clientPublicKey: clientIdentity.signingPublicKey,
            daemonPublicKey: daemonPublicKey,
            clientNonce: hello.clientNonce,
            daemonNonce: challenge.daemonNonce,
            channelBinding: challenge.channelBinding
        )
        // The signature is checked with the key that the client already trusts, never with the
        // key that the frame names.
        guard challenge.daemonNonce.count == AdminHandshakeCrypto.nonceLength,
              NodeIdentity.verify(
                  signature: challenge.signature,
                  for: AdminHandshakeCrypto.challengeMessage(transcript),
                  publicKey: daemonPublicKey
              ) else {
            throw DaemonError.unauthorized("The host that answered is not the paired daemon (its signature does not match).")
        }
        guard isExpectedBinding(challenge.channelBinding) else {
            throw DaemonError.unauthorized(
                "The secure channel to the daemon ends somewhere else. Another host may be intercepting the connection."
            )
        }
        return transcript
    }
}

/// ``AdminFrameTransport`` over a frame stream and a pair of closures.
struct StreamBackedAdminTransport: AdminFrameTransport, Sendable {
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

// MARK: - Daemon Side

/// Runs the daemon side of the admin handshake.
enum AdminServerHandshake {
    /// A client that proved its key and the role that this daemon gives to that key.
    struct AuthenticatedClient: Sendable {
        let publicKeyHex: String
        let role: AdminRole
        let ack: AdminDirectHandshakeAck
    }

    /// Runs frames 1 to 3 and returns the authenticated client. The caller sends frame 4.
    ///
    /// - Parameters:
    ///   - channelBinding: This side's ``AdminChannelBinding``.
    ///   - requiredClientKeyHex: When set, the only client key accepted. A WebRTC session uses
    ///     the key that signed the SDP offer.
    static func authenticate(
        frames: inout AsyncStream<Data>.AsyncIterator,
        transport: any AdminFrameTransport,
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        channelBinding: String,
        requiredClientKeyHex: String?
    ) async throws -> AuthenticatedClient {
        guard let helloFrame = await frames.next() else {
            throw DaemonError.operationFailed("Connection closed before the handshake.")
        }
        guard let hello = try? CBORCodableDecoder().decode(AdminHandshakeHello.self, from: helloFrame),
              hello.version == AdminHandshakeHello.currentVersion else {
            // Includes clients that open with a bare pairing or auth proof. Such a proof is not
            // bound to a channel, so it is refused even when it would verify.
            throw DaemonError.unauthorized("This daemon requires the signed admin handshake. Update AfterTalk on the client.")
        }
        guard let clientKey = Data(p2pHexString: hello.clientPublicKeyHex), clientKey.count == 32,
              hello.clientNonce.count == AdminHandshakeCrypto.nonceLength else {
            throw DaemonError.unauthorized("Malformed client key or nonce.")
        }
        let clientKeyHex = clientKey.p2pHexString
        if let requiredClientKeyHex, requiredClientKeyHex.lowercased() != clientKeyHex {
            throw DaemonError.unauthorized("The client key differs from the key that signed the connection offer.")
        }

        let daemonNonce = AdminHandshakeCrypto.randomNonce()
        let transcript = AdminHandshakeCrypto.transcript(
            clientPublicKey: clientKey,
            daemonPublicKey: daemonIdentity.signingPublicKey,
            clientNonce: hello.clientNonce,
            daemonNonce: daemonNonce,
            channelBinding: channelBinding
        )
        let challenge = AdminHandshakeChallenge(
            version: AdminHandshakeHello.currentVersion,
            daemonPublicKeyHex: daemonIdentity.peerID,
            daemonNonce: daemonNonce,
            channelBinding: channelBinding,
            signature: try daemonIdentity.sign(AdminHandshakeCrypto.challengeMessage(transcript))
        )
        try await transport.sendFrame(try CBORCodableEncoder().encode(challenge))

        guard let proofFrame = await frames.next() else {
            throw DaemonError.operationFailed("Connection closed during the handshake.")
        }
        switch try CBORCodableDecoder().decode(AdminDirectHandshake.self, from: proofFrame) {
        case .pair(let request):
            guard request.clientPublicKeyHex.lowercased() == clientKeyHex else {
                throw DaemonError.unauthorized("The client key changed during the handshake.")
            }
            let result = try await dispatcher.handlePairingRequest(request, sessionTranscript: transcript)
            return AuthenticatedClient(
                publicKeyHex: clientKeyHex,
                role: result.role,
                ack: .accepted(
                    hostName: result.hostName,
                    hostID: result.hostID,
                    daemonPeerID: result.daemonPeerID,
                    role: result.role,
                    pairingResult: result
                )
            )

        case .auth(_, let claimedKeyHex, _, let signature):
            guard claimedKeyHex.lowercased() == clientKeyHex,
                  NodeIdentity.verify(
                      signature: signature,
                      for: AdminHandshakeCrypto.authMessage(transcript),
                      publicKey: clientKey
                  ) else {
                throw DaemonError.unauthorized("Ed25519 mutual auth signature failed.")
            }
            // The role belongs to the key that made the signature. `clientPeerID` in the frame
            // is only what the client says about itself and must not be looked up.
            guard let role = await dispatcher.roleForPeer(clientKeyHex) else {
                throw DaemonError.unauthorized("Client Ed25519 key is not authorized on this daemon.")
            }
            let config = await dispatcher.currentConfig()
            return AuthenticatedClient(
                publicKeyHex: clientKeyHex,
                role: role,
                ack: .accepted(
                    hostName: config.hostName,
                    hostID: config.hostID,
                    daemonPeerID: daemonIdentity.peerCode,
                    role: role,
                    pairingResult: nil
                )
            )
        }
    }
}

// MARK: - Inbound Memory Budget

/// Limits the bytes that a socket handler queues for a session that has not read them yet.
///
/// Before authentication the limit is small: anyone who can reach the port could otherwise make
/// the daemon hold frames without end.
final class AdminInboundBudget: @unchecked Sendable {
    /// A handshake frame is a few hundred bytes.
    static let handshakeLimit = 64 * 1024
    /// Room for several of the largest control frames (16 MiB).
    static let sessionLimit = 64 * 1024 * 1024

    private let lock = NSLock()
    private var limit: Int
    private var queued = 0

    init(limit: Int = handshakeLimit) {
        self.limit = limit
    }

    /// Largest amount of data that may be queued now.
    var currentLimit: Int { lock.withLock { limit } }

    /// Counts a frame that is about to be queued. Returns `false` when it exceeds the limit.
    func admit(_ byteCount: Int) -> Bool {
        lock.withLock {
            guard queued + byteCount <= limit else { return false }
            queued += byteCount
            return true
        }
    }

    /// Releases a frame that the session has read.
    func release(_ byteCount: Int) {
        lock.withLock { queued = max(0, queued - byteCount) }
    }

    /// Raises the limit once the peer has authenticated.
    func sessionAuthenticated() {
        lock.withLock { limit = Self.sessionLimit }
    }
}

#endif
