// AdminHandshake.swift
// AfterTalkDaemon
//
// Mutually authenticated, encrypted opening handshake (version 3) of every remote admin channel: the
// local TCP control socket, LAN `ws://` / `wss://`, and the WebRTC `"admin"` DataChannel.
//
// This is AfterTalk's own protocol (docs/P2P_PROTOCOL.md section 10.1). Each frame is one RFC 8949
// CBOR value; frames 3 and 4 and everything after them are encrypted records (`RecordSealer`):
//
//   1. client -> daemon  AdminHandshakeHello      one-time X-Wing public key
//   2. daemon -> client  AdminHandshakeChallenge  daemon keys, X-Wing ciphertext, daemon signature
//   3. client -> daemon  AdminHandshakeProof      client keys, client signature, proof of an invite
//   4. daemon -> client  AdminHandshakeAck
//
// The client already knows the daemon's ID, the hash of its keys, from the pairing key or from an
// earlier pairing. It says nothing about itself before frame 2 has proved that the daemon holds
// those keys and the frame has set up the encryption. Someone in the middle who forwards everything
// sees only ciphertext, so the channel below does not have to be identified or trusted. There is no
// fallback to an older exchange, because an attacker could always ask for it.

#if !os(WASI)

import Foundation
import AppleTalkP2P
import Crypto
import HybridCrypto
import Utilities

// MARK: - Wire Frames

/// Frame 1 of the admin handshake: a one-time key for this connection.
struct AdminHandshakeHello: Codable, Sendable {
    /// Handshake version spoken by this build.
    static let currentVersion = 3

    var version: Int
    /// X-Wing public key, 1,216 bytes. Its private half exists only until frame 2 arrives.
    var keyExchange: Data

    enum CodingKeys: String, CodingKey {
        case version = "handshake_version"
        case keyExchange = "key_exchange"
    }
}

/// Frame 2 of the admin handshake: proof that the daemon owns the keys the client expects.
struct AdminHandshakeChallenge: Codable, Sendable {
    var version: Int
    /// The daemon's ``NodePublicKeys/bundle``.
    var daemonKeys: Data
    /// X-Wing ciphertext, 1,120 bytes, for the key in frame 1.
    var keyExchange: Data
    /// Signature over ``AdminHandshakeCrypto/challengeMessage(hello:daemonID:keyExchange:)``.
    var signature: Data

    enum CodingKeys: String, CodingKey {
        case version = "handshake_version"
        case daemonKeys = "daemon_keys"
        case keyExchange = "key_exchange"
        case signature
    }
}

/// Frame 3 of the admin handshake, encrypted: who the client is and why it may connect.
struct AdminHandshakeProof: Codable, Sendable {
    /// The client's ``NodePublicKeys/bundle``.
    var clientKeys: Data
    /// Name that the user gave the client. The daemon stores it when it pairs.
    var clientLabel: String
    /// Proof of a single-use `aftadmin1...` key
    /// (``AdminPairingAuthority/pairingProof(secretHash:clientID:daemonID:transcriptHash:)``), or
    /// nil for a client that has paired before.
    var pairingProof: Data?
    /// Signature over ``AdminHandshakeCrypto/proofMessage(transcriptHash:pairingProof:)``.
    var signature: Data

    enum CodingKeys: String, CodingKey {
        case clientKeys = "client_keys"
        case clientLabel = "client_label"
        case pairingProof = "pairing_proof"
        case signature
    }
}

/// Frame 4 of the admin handshake, encrypted. A daemon that refuses frame 1 sends a rejection in
/// the clear, because there are no keys yet; nobody can tell who wrote that one.
public enum AdminHandshakeAck: Codable, Equatable, Sendable {
    case accepted(
        hostName: String,
        hostID: String,
        daemonPeerID: String,
        role: AdminRole,
        pairingResult: AdminPairingResult?
    )
    case rejected(String)
}

// MARK: - Transcript & Signatures

/// What both sides of the admin handshake sign and hash. `scripts/wasm/admin/admin-crypto.mjs` does
/// the same.
enum AdminHandshakeCrypto {
    /// Purposes of the two signatures (`HybridSignature` context), so that neither can be passed
    /// off as the other or as a peer-to-peer message.
    static let daemonLabel = "aftertalk.admin-daemon.v2"
    static let clientLabel = "aftertalk.admin-client.v2"
    /// The channel name that ``SessionSecrets`` derives the keys for.
    private static let channel = "admin"
    private static let transcriptDomain = Data("aftertalk.admin-session.v3".utf8)

    /// `SHA-256(frame 1) || daemon ID || X-Wing ciphertext`. The daemon ID is a hash of all the
    /// daemon's keys, and frame 1 holds the client's one-time key.
    static func challengeMessage(hello: Data, daemonID: Data, keyExchange: Data) -> Data {
        Data(SHA256.hash(data: hello)) + daemonID + keyExchange
    }

    /// SHA-256 over both frames that were sent in the clear, byte for byte.
    static func transcriptHash(hello: Data, challenge: Data) -> Data {
        Data(SHA256.hash(
            data: transcriptDomain + Data(SHA256.hash(data: hello)) + Data(SHA256.hash(data: challenge))
        ))
    }

    /// `transcript hash || pairing proof`. Both have a fixed length, so with and without a proof
    /// are two different messages.
    static func proofMessage(transcriptHash: Data, pairingProof: Data?) -> Data {
        transcriptHash + (pairingProof ?? Data())
    }

    /// The keys of one side. The client created the one-time key, so it is the initiator.
    static func keys(
        sharedSecret: SymmetricKey, transcriptHash: Data, sender: SessionSecrets.Sender
    ) -> (send: SymmetricKey, receive: SymmetricKey) {
        let secrets = SessionSecrets(sharedSecret: sharedSecret, transcriptHash: transcriptHash)
        return (secrets.key(channel: channel, sender: sender), secrets.key(channel: channel, sender: sender.opposite))
    }
}

// MARK: - Encrypted Frames

/// Encrypts the frames that one side sends. Several tasks may send at once.
///
/// The receiver accepts records only in the order of their counters (`RecordOpener.Order.strict`),
/// so a frame is encrypted only when the one before it was handed to the transport.
actor AdminRecordSender {
    private let transport: any AdminFrameTransport
    private var sealer: RecordSealer
    private var isSending = false
    private var hasFailed = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(transport: any AdminFrameTransport, key: SymmetricKey) {
        self.transport = transport
        sealer = RecordSealer(key: key)
    }

    func send(_ frame: Data) async throws {
        // Checked first: a record that was numbered but not sent would end the connection.
        guard frame.count + SecureRecord.overhead <= transport.maximumFrameByteCount else {
            throw DaemonError.operationFailed("The message is too large for this connection.")
        }
        if isSending {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            isSending = true
        }
        defer {
            // The next sender takes over without a gap in which another one could get in.
            if waiting.isEmpty { isSending = false } else { waiting.removeFirst().resume() }
        }
        guard !hasFailed else { throw DaemonError.operationFailed("The admin connection is closed.") }
        do {
            try await transport.sendFrame(sealer.seal(frame))
        } catch {
            hasFailed = true
            await transport.close()
            throw error
        }
    }
}

// MARK: - Client Side

/// Runs the client side of the admin handshake over any ``AdminFrameTransport``.
enum AdminClientHandshake {
    /// How the client proves that it may connect.
    enum Credential: Sendable {
        /// Single-use `aftadmin1...` key. The secret itself is never sent.
        case pairingKey(AdminPairingKey, clientLabel: String)
        /// Keys that an earlier pairing authorised.
        case pairedIdentity
    }

    /// Verifies the daemon, proves the client's credential, and returns a started RPC client.
    ///
    /// - Parameter daemonID: Hash of the keys that the daemon must prove it holds.
    static func establish(
        over transport: any AdminFrameTransport,
        clientIdentity: NodeIdentity,
        daemonID: Data,
        credential: Credential,
        timeout: Duration = .seconds(15)
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        let watchdog = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { await transport.close() }
        }
        defer { watchdog.cancel() }

        let incoming = transport.incomingFrames
        var frames = incoming.makeAsyncIterator()
        do {
            let oneTimeKey = try XWingPrivateKey()
            let hello = try CBORCodableEncoder().encode(AdminHandshakeHello(
                version: AdminHandshakeHello.currentVersion, keyExchange: oneTimeKey.publicKey
            ))
            try await transport.sendFrame(hello)

            guard let challenge = await frames.next() else {
                throw DaemonError.operationFailed("The daemon closed the connection before it identified itself.")
            }
            let sharedSecret = try verifyChallenge(challenge, hello: hello, oneTimeKey: oneTimeKey, daemonID: daemonID)
            let transcriptHash = AdminHandshakeCrypto.transcriptHash(hello: hello, challenge: challenge)
            let keys = AdminHandshakeCrypto.keys(
                sharedSecret: sharedSecret, transcriptHash: transcriptHash, sender: .initiator
            )
            let sender = AdminRecordSender(transport: transport, key: keys.send)
            var opener = RecordOpener(key: keys.receive, order: .strict)

            try Task.checkCancellation()
            try await sender.send(CBORCodableEncoder().encode(proof(
                of: credential, clientIdentity: clientIdentity, daemonID: daemonID, transcriptHash: transcriptHash
            )))
            let response: Data?
            if case .pairingKey = credential {
                // P2P_PROTOCOL.md §10, frames 3–4. Once the proof is sent, the
                // daemon can spend the invite. A cancelled AsyncStream.next()
                // would discard the reply. Give this one read its own task,
                // still bounded by the handshake watchdog. The main iterator
                // resumes only after this reader finishes.
                response = await Task {
                    var reply = incoming.makeAsyncIterator()
                    return await reply.next()
                }.value
            } else {
                response = await frames.next()
            }
            guard let ackRecord = response else {
                throw DaemonError.operationFailed("The daemon closed the connection before it accepted the handshake.")
            }
            let ack = try CBORCodableDecoder().decode(AdminHandshakeAck.self, from: opener.open(ackRecord))
            if case .rejected(let reason) = ack {
                throw DaemonError.unauthorized(reason)
            }

            // The iterator owns the rest of the stream, so its frames go to the client through
            // a new stream.
            let (rest, continuation) = AsyncStream.makeStream(of: Data.self)
            Task { [opener] in
                var opener = opener
                var remaining = frames
                while let record = await remaining.next() {
                    guard let frame = try? opener.open(record) else {
                        await transport.close()
                        break
                    }
                    continuation.yield(frame)
                }
                continuation.finish()
            }
            let client = RemoteAdminClient(transport: StreamBackedAdminTransport(
                incomingFrames: rest,
                send: { try await sender.send($0) },
                closeHandler: { await transport.close() }
            ))
            await client.start()
            return (client, ack)
        } catch {
            await transport.close()
            throw error
        }
    }

    /// Checks frame 2 and returns the secret that it agreed on.
    private static func verifyChallenge(
        _ frame: Data, hello: Data, oneTimeKey: XWingPrivateKey, daemonID: Data
    ) throws -> SymmetricKey {
        guard let challenge = try? CBORCodableDecoder().decode(AdminHandshakeChallenge.self, from: frame),
              challenge.version == AdminHandshakeHello.currentVersion else {
            // Another version answers the hello with a rejection. The text is not authenticated, so
            // it is not shown.
            throw DaemonError.unauthorized(
                "The daemon does not support this version of the admin handshake. Install the same version of AfterTalk on both sides."
            )
        }
        // The client knows only the hash of the keys, and any keys with another hash are refused.
        guard let daemonKeys = NodePublicKeys(bundle: challenge.daemonKeys), daemonKeys.id == daemonID,
              HybridSignature.verify(
                  challenge.signature,
                  for: AdminHandshakeCrypto.challengeMessage(
                      hello: hello, daemonID: daemonID, keyExchange: challenge.keyExchange
                  ),
                  context: AdminHandshakeCrypto.daemonLabel, publicKey: daemonKeys.signingKey
              ) else {
            throw DaemonError.unauthorized("The host that answered is not the paired daemon (its keys or signature do not match).")
        }
        return try oneTimeKey.decapsulate(challenge.keyExchange)
    }

    /// Builds frame 3.
    private static func proof(
        of credential: Credential, clientIdentity: NodeIdentity, daemonID: Data, transcriptHash: Data
    ) throws -> AdminHandshakeProof {
        let label: String
        let pairingProof: Data?
        switch credential {
        case .pairingKey(let key, let clientLabel):
            label = clientLabel
            pairingProof = AdminPairingAuthority.pairingProof(
                secretHash: Data(SHA256.hash(data: key.oneTimeSecret)),
                clientID: clientIdentity.keys.publicKeys.id, daemonID: daemonID, transcriptHash: transcriptHash
            )
        case .pairedIdentity:
            label = ""
            pairingProof = nil
        }
        return AdminHandshakeProof(
            clientKeys: clientIdentity.keys.publicKeys.bundle,
            clientLabel: label,
            pairingProof: pairingProof,
            signature: try clientIdentity.keys.sign(
                AdminHandshakeCrypto.proofMessage(transcriptHash: transcriptHash, pairingProof: pairingProof),
                context: AdminHandshakeCrypto.clientLabel
            )
        )
    }
}

/// ``AdminFrameTransport`` over a frame stream and a pair of closures.
struct StreamBackedAdminTransport: AdminFrameTransport, Sendable {
    let incomingFrames: AsyncStream<Data>
    let send: @Sendable (Data) async throws -> Void
    let closeHandler: @Sendable () async -> Void
    var maximumFrameByteCount = 16 * 1024 * 1024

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
    /// A client that proved its keys, the role that this daemon gives it, and the encryption of the
    /// connection to it.
    struct AuthenticatedClient: Sendable {
        let peerID: String
        let role: AdminRole
        /// The place for its session, if it used an invite in this handshake.
        let place: UUID?
        let ack: AdminHandshakeAck
        let sender: AdminRecordSender
        var opener: RecordOpener
    }

    /// Runs frames 1 to 3 and returns the authenticated client. The caller sends frame 4 for a
    /// client that is let in; a refused one has been told why before this throws.
    ///
    /// - Parameter requiredClientID: When set, the only peer ID accepted. A WebRTC session uses the
    ///   one that signed the offer.
    static func authenticate(
        frames: inout AsyncStream<Data>.AsyncIterator,
        transport: any AdminFrameTransport,
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        requiredClientID: String?
    ) async throws -> AuthenticatedClient {
        var sender: AdminRecordSender?
        do {
            guard let helloFrame = await frames.next() else {
                throw DaemonError.operationFailed("Connection closed before the handshake.")
            }
            guard let hello = try? CBORCodableDecoder().decode(AdminHandshakeHello.self, from: helloFrame),
                  hello.version == AdminHandshakeHello.currentVersion,
                  let (ciphertext, sharedSecret) = try? XWing.encapsulate(to: hello.keyExchange) else {
                throw DaemonError.unauthorized(
                    "This daemon requires another version of the admin handshake. Install the same version of AfterTalk on both sides."
                )
            }

            let daemonKeys = daemonIdentity.keys.publicKeys
            let challenge = try CBORCodableEncoder().encode(AdminHandshakeChallenge(
                version: AdminHandshakeHello.currentVersion,
                daemonKeys: daemonKeys.bundle,
                keyExchange: ciphertext,
                signature: try daemonIdentity.keys.sign(
                    AdminHandshakeCrypto.challengeMessage(
                        hello: helloFrame, daemonID: daemonKeys.id, keyExchange: ciphertext
                    ),
                    context: AdminHandshakeCrypto.daemonLabel
                )
            ))
            let transcriptHash = AdminHandshakeCrypto.transcriptHash(hello: helloFrame, challenge: challenge)
            let keys = AdminHandshakeCrypto.keys(
                sharedSecret: sharedSecret, transcriptHash: transcriptHash, sender: .responder
            )
            try await transport.sendFrame(challenge)

            guard let proofRecord = await frames.next() else {
                throw DaemonError.operationFailed("Connection closed during the handshake.")
            }
            var opener = RecordOpener(key: keys.receive, order: .strict)
            guard let proofFrame = try? opener.open(proofRecord) else {
                throw DaemonError.unauthorized("The client's proof could not be decrypted.")
            }
            let encrypted = AdminRecordSender(transport: transport, key: keys.send)
            sender = encrypted
            let (client, ack) = try await admit(
                CBORCodableDecoder().decode(AdminHandshakeProof.self, from: proofFrame),
                transcriptHash: transcriptHash, dispatcher: dispatcher, daemonIdentity: daemonIdentity,
                requiredClientID: requiredClientID
            )
            return AuthenticatedClient(
                peerID: client.peerID, role: ack.role, place: ack.place,
                ack: ack.frame, sender: encrypted, opener: opener
            )
        } catch {
            if let rejection = try? CBORCodableEncoder().encode(AdminHandshakeAck.rejected(error.localizedDescription)) {
                if let sender {
                    try? await sender.send(rejection)
                } else {
                    try? await transport.sendFrame(rejection)
                }
            }
            throw error
        }
    }

    /// Checks frame 3 and decides on the role of the client.
    private static func admit(
        _ proof: AdminHandshakeProof, transcriptHash: Data, dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity, requiredClientID: String?
    ) async throws -> (client: NodePublicKeys, ack: (role: AdminRole, place: UUID?, frame: AdminHandshakeAck)) {
        guard let client = NodePublicKeys(bundle: proof.clientKeys),
              HybridSignature.verify(
                  proof.signature,
                  for: AdminHandshakeCrypto.proofMessage(
                      transcriptHash: transcriptHash, pairingProof: proof.pairingProof
                  ),
                  context: AdminHandshakeCrypto.clientLabel, publicKey: client.signingKey
              ) else {
            throw DaemonError.unauthorized("The client's signature does not match.")
        }
        if let requiredClientID, requiredClientID != client.peerID {
            throw DaemonError.unauthorized("The client differs from the one that signed the connection offer.")
        }

        if let pairingProof = proof.pairingProof {
            let (result, place) = try await dispatcher.handlePairing(
                clientID: client.id, clientLabel: proof.clientLabel, pairingProof: pairingProof,
                transcriptHash: transcriptHash
            )
            return (client, (result.role, place, .accepted(
                hostName: result.hostName, hostID: result.hostID, daemonPeerID: result.daemonPeerID,
                role: result.role, pairingResult: result
            )))
        }
        guard let role = await dispatcher.roleForPeer(client.peerID) else {
            throw DaemonError.unauthorized("This client is not authorized on the daemon.")
        }
        let config = await dispatcher.currentConfig()
        return (client, (role, nil, .accepted(
            hostName: config.hostName, hostID: config.hostID, daemonPeerID: daemonIdentity.peerCode,
            role: role, pairingResult: nil
        )))
    }
}

// MARK: - Inbound Memory Budget

/// Limits the bytes that a socket handler queues for a session that has not read them yet.
///
/// Before authentication the limit is small: anyone who can reach the port could otherwise make
/// the daemon hold frames without end.
final class AdminInboundBudget: Sendable {
    /// The largest handshake frame, the client's proof with its keys, is about 7 KB.
    static let handshakeLimit = 64 * 1024
    /// Room for several of the largest control frames (16 MiB).
    static let sessionLimit = 64 * 1024 * 1024

    /// What a queued frame needs besides its bytes. Otherwise empty frames would cost nothing.
    static let frameOverhead = 128

    private struct State {
        var limit: Int
        var queued = 0
        /// Bytes that arrived before the peer authenticated; nil afterwards.
        var unauthenticatedBytes: Int? = 0
    }

    private let state: Locked<State>

    private let onAuthenticated: @Sendable () -> Void

    /// - Parameter onAuthenticated: Called once the peer has authenticated.
    init(limit: Int = handshakeLimit, onAuthenticated: @escaping @Sendable () -> Void = {}) {
        state = Locked(State(limit: limit))
        self.onAuthenticated = onAuthenticated
    }

    /// Largest amount of data that may be queued now.
    var currentLimit: Int { state.withLock { $0.limit } }

    /// Counts a frame that is about to be queued. Returns `false` when it exceeds the limit.
    func admit(_ byteCount: Int) -> Bool {
        state.withLock { state in
            guard state.queued + byteCount + Self.frameOverhead <= state.limit else { return false }
            state.queued += byteCount + Self.frameOverhead
            return true
        }
    }

    /// Releases a frame that the session has read.
    func release(_ byteCount: Int) {
        state.withLock { $0.queued = max(0, $0.queued - byteCount - Self.frameOverhead) }
    }

    /// Counts bytes as they arrive, before anything puts them together to frames. Returns `false`
    /// when a peer that has not authenticated has sent more than the handshake can need.
    func admitUnframed(_ byteCount: Int) -> Bool {
        state.withLock { state in
            guard let received = state.unauthenticatedBytes else { return true }
            state.unauthenticatedBytes = received + byteCount
            return received + byteCount <= 2 * Self.handshakeLimit
        }
    }

    /// Raises the limit once the peer has authenticated.
    func sessionAuthenticated() {
        state.withLock { state in
            state.limit = Self.sessionLimit
            state.unauthenticatedBytes = nil
        }
        onAuthenticated()
    }
}

#endif
