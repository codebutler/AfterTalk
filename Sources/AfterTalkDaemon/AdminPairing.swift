// AdminPairing.swift
// AfterTalkDaemon
//
// Single-key one-time remote admin pairing (`aftadmin1...` / `aftertalk://admin/...`)
// and constant-time HMAC-SHA256 + Ed25519 verification with immediate single-use burn.
//
// Wire specification:
// - Key encoding: BIP-173 Bech32 with HRP `"aftadmin"`, carrying a 65-byte payload:
//     [0]       version = 0x01
//     [1..32]   daemonPeerID (32-byte raw Ed25519 public key of the daemon host)
//     [33..64]  oneTimeSecret (32-byte / 256-bit CSPRNG secret)
// - Invite URI format:
//     `aftertalk://admin/<aftadmin1...>[?name=<hostName>&relay=<wss://...>]`
// - Daemon persistence:
//     The daemon NEVER stores `oneTimeSecret` on disk — only `SHA256(oneTimeSecret)`
//     hex + role (`admin` | `read_only`) + expiration timestamp in `daemon.json`.
// - Pairing proof (frame 3 of the admin handshake, see AdminHandshake.swift):
//     `HMAC-SHA256(key: SHA256(oneTimeSecret),
//                  message: clientPublicKey || daemonPublicKey || nonce || sessionTranscript)`
//     The secret itself is never sent. The invite is burned immediately on first valid use.

public import Foundation
#if !os(WASI)
public import AppleTalkP2P
import Crypto
#else
import AppleTalkP2P
#endif

// MARK: - Parsed Single-Use Admin Pairing Key (`aftadmin1...`)

/// Decoded single-use `aftadmin1...` pairing key encoding the daemon's authentic
/// Ed25519 public key (`daemonPeerID`) and a 256-bit `oneTimeSecret`.
public struct AdminPairingKey: Equatable, Hashable, Sendable {
    /// Bech32 human-readable prefix for single-use admin pairing keys.
    public static let bech32HRP = "aftadmin"
    /// Current binary payload version byte.
    public static let payloadVersion: UInt8 = 0x01
    /// Fixed binary payload size: 1 (version) + 32 (daemon Ed25519 pubkey) + 32 (secret) = 65 bytes.
    public static let payloadByteCount = 65

    /// Lowercase 64-hex-char Ed25519 public key of the daemon host.
    public let daemonPeerID: String
    /// Raw 32-byte Ed25519 public key of the daemon host.
    public let daemonPublicKeyBytes: Data
    /// 256-bit (32-byte) single-use pairing secret.
    public let oneTimeSecret: Data
    /// Optional friendly host name hint from `aftertalk://admin/...?name=...`.
    public let hostNameHint: String?
    /// Optional custom Nostr relay hints from `aftertalk://admin/...?relay=...`.
    public let relayHints: [String]

    public init(
        daemonPublicKeyBytes: Data,
        oneTimeSecret: Data,
        hostNameHint: String? = nil,
        relayHints: [String] = []
    ) throws {
        guard daemonPublicKeyBytes.count == 32 else {
            throw DaemonError.invalidArgument("daemonPublicKeyBytes must be exactly 32 bytes.")
        }
        guard oneTimeSecret.count == 32 else {
            throw DaemonError.invalidArgument("oneTimeSecret must be exactly 32 bytes.")
        }
        self.daemonPublicKeyBytes = daemonPublicKeyBytes
        self.daemonPeerID = daemonPublicKeyBytes.map { byte in
            let hi = byte >> 4
            let lo = byte & 0x0F
            let hex = Array("0123456789abcdef")
            return "\(hex[Int(hi)])\(hex[Int(lo)])"
        }.joined()
        self.oneTimeSecret = oneTimeSecret
        self.hostNameHint = hostNameHint
        self.relayHints = relayHints
    }

    /// Encodes the pairing key as a single copy-pasteable Bech32 `aftadmin1...` string.
    public func encodedKey() -> String {
        var payload = Data(capacity: Self.payloadByteCount)
        payload.append(Self.payloadVersion)
        payload.append(daemonPublicKeyBytes)
        payload.append(oneTimeSecret)
        return Bech32.encode(hrp: Self.bech32HRP, data: payload)
    }

    /// Encodes the pairing key as an `aftertalk://admin/<aftadmin1...>` deep-link URI.
    public func encodedURI() -> String {
        var uri = "aftertalk://admin/\(encodedKey())"
        var queryItems: [String] = []
        if let name = hostNameHint?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
           let escaped = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            queryItems.append("name=\(escaped)")
        }
        for relay in relayHints {
            if let escaped = relay.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                queryItems.append("relay=\(escaped)")
            }
        }
        if !queryItems.isEmpty {
            uri += "?" + queryItems.joined(separator: "&")
        }
        return uri
    }

    /// Parses either a raw `aftadmin1...` Bech32 key or an `aftertalk://admin/...` URI.
    public static func parse(_ raw: String) throws -> AdminPairingKey {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DaemonError.invalidArgument("Admin pairing key must not be empty.")
        }

        var keyToken = trimmed
        var hostNameHint: String? = nil
        var relayHints: [String] = []

        if trimmed.lowercased().hasPrefix("aftertalk://admin/") {
            guard let comps = URLComponents(string: trimmed) else {
                throw DaemonError.invalidArgument("Malformed aftertalk://admin/ URI.")
            }
            let path = String(comps.path.drop(while: { $0 == "/" }).reversed().drop(while: { $0 == "/" }).reversed())
            guard !path.isEmpty else {
                throw DaemonError.invalidArgument("Missing aftadmin1... key in aftertalk://admin/ URI.")
            }
            keyToken = path
            for item in comps.queryItems ?? [] {
                if item.name == "name", let v = item.value, !v.isEmpty {
                    hostNameHint = v
                } else if item.name == "relay", let v = item.value, !v.isEmpty {
                    relayHints.append(v)
                }
            }
        }

        guard let decoded = Bech32.decode(keyToken),
              decoded.hrp == Self.bech32HRP else {
            throw DaemonError.invalidArgument("Invalid admin pairing key (expected 'aftadmin1...' or 'aftertalk://admin/...').")
        }
        guard decoded.data.count == Self.payloadByteCount else {
            throw DaemonError.invalidArgument("Invalid admin pairing key payload length (\(decoded.data.count) bytes, expected \(Self.payloadByteCount)).")
        }
        guard decoded.data[0] == Self.payloadVersion else {
            throw DaemonError.invalidArgument("Unsupported admin pairing key version \(decoded.data[0]).")
        }
        let pubKey = decoded.data.subdata(in: 1..<33)
        let secret = decoded.data.subdata(in: 33..<65)
        return try AdminPairingKey(
            daemonPublicKeyBytes: pubKey,
            oneTimeSecret: secret,
            hostNameHint: hostNameHint,
            relayHints: relayHints
        )
    }
}

// MARK: - Signed Pairing Request & Response (Sealed Nostr Inbox / Direct Transport)

/// Client-to-daemon pairing proof proving possession of the single-use `oneTimeSecret`
/// and the client's Ed25519 private key.
///
/// The request proves the secret without containing it, so a host that receives the request
/// cannot pair with it: the proof covers the daemon's key and the handshake transcript.
public struct AdminPairingRequest: Codable, Equatable, Sendable {
    public var clientPeerID: String
    public var clientPublicKeyHex: String
    public var clientFingerprint: String
    public var clientLabel: String
    public var daemonPeerID: String
    /// 32-byte random nonce bound into the HMAC proof and Ed25519 signature.
    public var nonce: Data
    /// RFC 2104 `HMAC-SHA256(key: SHA256(oneTimeSecret), message: clientPubKey || daemonPubKey || nonce || sessionTranscript)`.
    public var hmacProof: Data
    /// Ed25519 signature over
    /// `SHA256("aftertalk-admin-pair-v2" || clientPubKey || daemonPubKey || nonce || hmacProof || sessionTranscript)`.
    public var signature: Data
    public var timestamp: Date

    enum CodingKeys: String, CodingKey {
        case clientPeerID = "client_peer_id"
        case clientPublicKeyHex = "client_public_key_hex"
        case clientFingerprint = "client_fingerprint"
        case clientLabel = "client_label"
        case daemonPeerID = "daemon_peer_id"
        case nonce
        case hmacProof = "hmac_proof"
        case signature
        case timestamp
    }

    public init(
        clientPeerID: String,
        clientPublicKeyHex: String,
        clientFingerprint: String,
        clientLabel: String,
        daemonPeerID: String,
        nonce: Data,
        hmacProof: Data,
        signature: Data,
        timestamp: Date = Date()
    ) {
        self.clientPeerID = clientPeerID
        self.clientPublicKeyHex = clientPublicKeyHex
        self.clientFingerprint = clientFingerprint
        self.clientLabel = clientLabel
        self.daemonPeerID = daemonPeerID
        self.nonce = nonce
        self.hmacProof = hmacProof
        self.signature = signature
        self.timestamp = timestamp
    }
}

/// Daemon response returned after accepting (and burning) a single-use pairing request.
public struct AdminPairingResult: Codable, Equatable, Sendable {
    public var hostName: String
    public var hostID: String
    public var daemonPeerID: String
    public var role: AdminRole
    public var authorizedKey: AuthorizedAdminKey

    enum CodingKeys: String, CodingKey {
        case hostName = "host_name"
        case hostID = "host_id"
        case daemonPeerID = "daemon_peer_id"
        case role
        case authorizedKey = "authorized_key"
    }

    public init(
        hostName: String,
        hostID: String,
        daemonPeerID: String,
        role: AdminRole,
        authorizedKey: AuthorizedAdminKey
    ) {
        self.hostName = hostName
        self.hostID = hostID
        self.daemonPeerID = daemonPeerID
        self.role = role
        self.authorizedKey = authorizedKey
    }
}

// MARK: - Cryptographic Pairing Authority (Non-WASI Native Daemon & CLI)

#if !os(WASI)

/// Generates, verifies, and burns single-use `aftadmin1...` pairing invites and
/// manages `authorizedAdmins` in `DaemonConfig`.
public enum AdminPairingAuthority {

    /// Default invite expiration (10 minutes).
    public static let defaultInviteTTLSeconds: Int = 600
    /// Domain-separation prefix for Ed25519 pairing transcript signatures.
    private static let signatureDomain = Data("aftertalk-admin-pair-v2".utf8)

    /// Generates a fresh single-use pairing key (`aftadmin1...`) and returns both
    /// the key to display once to the user and the hash-only ``PendingAdminInvite``
    /// to persist in `daemon.json`.
    public static func generateInvite(
        daemonIdentity: NodeIdentity,
        hostName: String,
        role: AdminRole = .admin,
        label: String = "",
        ttlSeconds: Int = defaultInviteTTLSeconds,
        relayHints: [String] = []
    ) throws -> (pairingKey: AdminPairingKey, pendingInvite: PendingAdminInvite, created: AdminInviteCreated) {
        let daemonPub = daemonIdentity.signingPublicKey
        let secret = randomBytes(count: 32)
        let secretHashHex = sha256Hex(secret)
        let now = Date()
        let expiresAt = now.addingTimeInterval(TimeInterval(max(30, ttlSeconds)))

        let pairingKey = try AdminPairingKey(
            daemonPublicKeyBytes: daemonPub,
            oneTimeSecret: secret,
            hostNameHint: hostName,
            relayHints: relayHints
        )
        let invite = PendingAdminInvite(
            secretHashHex: secretHashHex,
            role: role,
            label: label,
            createdAt: now,
            expiresAt: expiresAt
        )
        let created = AdminInviteCreated(
            inviteID: invite.id,
            adminKey: pairingKey.encodedKey(),
            adminURI: pairingKey.encodedURI(),
            role: role,
            label: label,
            expiresAt: expiresAt
        )
        return (pairingKey, invite, created)
    }

    /// Builds a signed client ``AdminPairingRequest`` proving possession of both the
    /// one-time pairing secret and the client's Ed25519 identity key.
    ///
    /// - Parameter sessionTranscript: Transcript hash of the live admin handshake. It ties the
    ///   proof to one connection to one daemon. A daemon always verifies with its own.
    public static func makePairingRequest(
        clientIdentity: NodeIdentity,
        clientLabel: String,
        pairingKey: AdminPairingKey,
        sessionTranscript: Data = Data()
    ) throws -> AdminPairingRequest {
        let nonce = randomBytes(count: 32)
        let clientPub = clientIdentity.signingPublicKey
        let hmacProof = computeHMACProof(
            oneTimeSecret: pairingKey.oneTimeSecret,
            clientPublicKey: clientPub,
            daemonPublicKey: pairingKey.daemonPublicKeyBytes,
            nonce: nonce,
            sessionTranscript: sessionTranscript
        )
        let transcript = signingTranscript(
            clientPublicKey: clientPub,
            daemonPublicKey: pairingKey.daemonPublicKeyBytes,
            nonce: nonce,
            hmacProof: hmacProof,
            sessionTranscript: sessionTranscript
        )
        let signature = try clientIdentity.sign(transcript)
        return AdminPairingRequest(
            clientPeerID: clientIdentity.peerCode,
            clientPublicKeyHex: clientIdentity.peerID,
            clientFingerprint: clientIdentity.fingerprint,
            clientLabel: clientLabel,
            daemonPeerID: pairingKey.daemonPeerID,
            nonce: nonce,
            hmacProof: hmacProof,
            signature: signature,
            timestamp: Date()
        )
    }

    /// Verifies an incoming ``AdminPairingRequest`` against `config.remoteManagement.pendingInvites`,
    /// **immediately burns** the matched single-use invite, and adds/updates the client's
    /// Ed25519 identity in `config.remoteManagement.authorizedAdmins`.
    public static func verifyAndConsumePairing(
        request: AdminPairingRequest,
        daemonIdentity: NodeIdentity,
        config: inout DaemonConfig,
        sessionTranscript: Data = Data(),
        now: Date = Date()
    ) throws -> AdminPairingResult {
        guard config.remoteManagement.enabled else {
            throw DaemonError.unauthorized("Remote Management is disabled on this daemon.")
        }
        guard request.daemonPeerID.lowercased() == daemonIdentity.peerID.lowercased() else {
            throw DaemonError.unauthorized("Pairing request daemonPeerID does not match this host.")
        }
        guard request.nonce.count == 32 else {
            throw DaemonError.unauthorized("Malformed pairing nonce length.")
        }
        guard let clientPub = hexToData(request.clientPublicKeyHex), clientPub.count == 32 else {
            throw DaemonError.unauthorized("Malformed client Ed25519 public key.")
        }

        // Purge expired invites before matching.
        config.remoteManagement.pendingInvites.removeAll { $0.isExpired(at: now) }

        // 1. Verify the RFC 8032 Ed25519 signature proving that the client owns clientPubKey.
        let transcript = signingTranscript(
            clientPublicKey: clientPub,
            daemonPublicKey: daemonIdentity.signingPublicKey,
            nonce: request.nonce,
            hmacProof: request.hmacProof,
            sessionTranscript: sessionTranscript
        )
        guard NodeIdentity.verify(signature: request.signature, for: transcript, publicKey: clientPub) else {
            throw DaemonError.unauthorized("Client Ed25519 signature verification failed.")
        }

        // 2. Find the invite whose key produces the RFC 2104 proof. The request does not say
        //    which invite it is for, because that hash is also the HMAC key.
        guard let matchIdx = config.remoteManagement.pendingInvites.firstIndex(where: { invite in
            guard let key = hexToData(invite.secretHashHex), key.count == 32 else { return false }
            return constantTimeEqual(
                hmacProof(
                    secretHash: key,
                    clientPublicKey: clientPub,
                    daemonPublicKey: daemonIdentity.signingPublicKey,
                    nonce: request.nonce,
                    sessionTranscript: sessionTranscript
                ),
                request.hmacProof
            )
        }) else {
            throw DaemonError.unauthorized("Invalid, expired, or already-used admin pairing key.")
        }

        // 3. Burn the one-time invite immediately before granting authorization.
        let consumedInvite = config.remoteManagement.pendingInvites.remove(at: matchIdx)

        // 4. Record (or upgrade) the client in `authorizedAdmins`.
        let canonicalPeerCode = Bech32.encode(hrp: "aft", data: clientPub)
        let label = !request.clientLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? request.clientLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            : (!consumedInvite.label.isEmpty ? consumedInvite.label : "Admin Client")

        let authorized: AuthorizedAdminKey
        if let existingIdx = config.remoteManagement.authorizedAdmins.firstIndex(where: {
            $0.peerID.caseInsensitiveCompare(canonicalPeerCode) == .orderedSame
                || $0.peerID.caseInsensitiveCompare(request.clientPublicKeyHex) == .orderedSame
        }) {
            var updated = config.remoteManagement.authorizedAdmins[existingIdx]
            updated.peerID = canonicalPeerCode
            updated.fingerprint = NodeIdentity.fingerprint(for: clientPub)
            updated.label = label
            updated.role = consumedInvite.role
            updated.lastSeenAt = now
            config.remoteManagement.authorizedAdmins[existingIdx] = updated
            authorized = updated
        } else {
            authorized = AuthorizedAdminKey(
                peerID: canonicalPeerCode,
                fingerprint: NodeIdentity.fingerprint(for: clientPub),
                label: label,
                role: consumedInvite.role,
                addedAt: now,
                lastSeenAt: now
            )
            config.remoteManagement.authorizedAdmins.append(authorized)
        }

        return AdminPairingResult(
            hostName: config.hostName,
            hostID: config.hostID,
            daemonPeerID: daemonIdentity.peerCode,
            role: authorized.role,
            authorizedKey: authorized
        )
    }

    /// Looks up the authorized ``AdminRole`` for a connecting client peer ID (accepting
    /// either canonical `aft1...` Bech32 peer code, 32-byte `aft1...`, or 64-char hex Ed25519 public key).
    public static func roleForClient(peerID: String, in config: DaemonConfig) -> AdminRole? {
        func extractSigningHex(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let ref = try? NodeIdentity.parsePeerReference(trimmed) {
                return ref.peerID.lowercased()
            }
            if let decoded = Bech32.decode(trimmed), decoded.hrp == "aft", decoded.data.count >= 32 {
                return decoded.data.prefix(32).map { String(format: "%02x", $0) }.joined()
            }
            if let bytes = hexToData(trimmed), bytes.count == 32 {
                return trimmed
            }
            return nil
        }

        let targetLower = peerID.lowercased()
        let targetHex = extractSigningHex(peerID)

        return config.remoteManagement.authorizedAdmins.first(where: { admin in
            let storedLower = admin.peerID.lowercased()
            if storedLower == targetLower { return true }
            if let targetHex, let storedHex = extractSigningHex(admin.peerID) {
                return storedHex == targetHex
            }
            return false
        })?.role
    }

    /// Computes the pairing proof
    /// `HMAC-SHA256(key: SHA256(oneTimeSecret), message: clientPub || daemonPub || nonce || sessionTranscript)`
    /// (RFC 2104).
    ///
    /// The key is the hash of the secret because that is all the daemon stores, so the client
    /// never has to send the secret for the daemon to check it.
    public static func computeHMACProof(
        oneTimeSecret: Data,
        clientPublicKey: Data,
        daemonPublicKey: Data,
        nonce: Data,
        sessionTranscript: Data = Data()
    ) -> Data {
        hmacProof(
            secretHash: Data(SHA256.hash(data: oneTimeSecret)),
            clientPublicKey: clientPublicKey,
            daemonPublicKey: daemonPublicKey,
            nonce: nonce,
            sessionTranscript: sessionTranscript
        )
    }

    private static func hmacProof(
        secretHash: Data,
        clientPublicKey: Data,
        daemonPublicKey: Data,
        nonce: Data,
        sessionTranscript: Data
    ) -> Data {
        // Every field has a fixed length (32 bytes each, transcript 32 or absent).
        var msg = Data()
        msg.append(clientPublicKey)
        msg.append(daemonPublicKey)
        msg.append(nonce)
        msg.append(sessionTranscript)
        let key = SymmetricKey(data: secretHash)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: key)
        return Data(mac)
    }

    private static func signingTranscript(
        clientPublicKey: Data,
        daemonPublicKey: Data,
        nonce: Data,
        hmacProof: Data,
        sessionTranscript: Data
    ) -> Data {
        var payload = Data()
        payload.append(signatureDomain)
        payload.append(clientPublicKey)
        payload.append(daemonPublicKey)
        payload.append(nonce)
        payload.append(hmacProof)
        payload.append(sessionTranscript)
        return Data(SHA256.hash(data: payload))
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func randomBytes(count: Int) -> Data {
        let key = SymmetricKey(size: SymmetricKeySize(bitCount: count * 8))
        return key.withUnsafeBytes { Data($0) }
    }

    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[a.index(a.startIndex, offsetBy: i)] ^ b[b.index(b.startIndex, offsetBy: i)]
        }
        return diff == 0
    }

    private static func hexToData(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0, !clean.isEmpty else { return nil }
        var out = Data()
        out.reserveCapacity(clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(b)
            idx = next
        }
        return out
    }
}

#endif
