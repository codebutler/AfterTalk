// AdminPairing.swift
// AfterTalkDaemon
//
// Single-key one-time remote admin pairing (`aftadmin1...` / `aftertalk://admin/...`)
// and constant-time HMAC-SHA256 verification with immediate single-use burn.
//
// Wire specification:
// - Key encoding: BIP-173 Bech32 with HRP `"aftadmin"`, carrying a 65-byte payload:
//     [0]       version = 0x02
//     [1..32]   daemonID (hash of the daemon's public keys, docs/P2P_PROTOCOL.md section 2.1)
//     [33..64]  oneTimeSecret (32-byte / 256-bit CSPRNG secret)
// - Invite URI format:
//     `aftertalk://admin/<aftadmin1...>[?name=<hostName>&relay=<wss://...>]`
// - Daemon persistence:
//     The daemon NEVER stores `oneTimeSecret` on disk — only `SHA256(oneTimeSecret)`
//     hex + role (`admin` | `read_only`) + expiration timestamp in `daemon.json`.
// - Pairing proof (frame 3 of the admin handshake, see AdminHandshake.swift):
//     `HMAC-SHA256(key: SHA256(oneTimeSecret), message: clientID || daemonID || transcriptHash)`
//     The secret itself is never sent. The invite is burned immediately on first valid use.

public import Foundation
#if !os(WASI)
public import AppleTalkP2P
import Crypto
import HybridCrypto
#else
import AppleTalkP2P
#endif
import Utilities

// MARK: - Parsed Single-Use Admin Pairing Key (`aftadmin1...`)

/// Decoded single-use `aftadmin1...` pairing key: the daemon's ID, which is the hash of its public
/// keys, and a 256-bit `oneTimeSecret`.
public struct AdminPairingKey: Equatable, Hashable, Sendable {
    /// Bech32 human-readable prefix for single-use admin pairing keys.
    public static let bech32HRP = "aftadmin"
    /// Current binary payload version byte.
    public static let payloadVersion: UInt8 = 0x02
    /// Fixed binary payload size: 1 (version) + 32 (daemon ID) + 32 (secret) = 65 bytes.
    public static let payloadByteCount = 65

    /// ``daemonID`` as 64 lowercase hex digits.
    public let daemonPeerID: String
    /// SHA-256 over the public keys of the daemon host.
    public let daemonID: Data
    /// 256-bit (32-byte) single-use pairing secret.
    public let oneTimeSecret: Data
    /// Optional friendly host name hint from `aftertalk://admin/...?name=...`.
    public let hostNameHint: String?
    /// Optional custom Nostr relay hints from `aftertalk://admin/...?relay=...`.
    public let relayHints: [String]

    public init(
        daemonID: Data,
        oneTimeSecret: Data,
        hostNameHint: String? = nil,
        relayHints: [String] = []
    ) throws {
        guard daemonID.count == 32 else {
            throw DaemonError.invalidArgument("daemonID must be exactly 32 bytes.")
        }
        guard oneTimeSecret.count == 32 else {
            throw DaemonError.invalidArgument("oneTimeSecret must be exactly 32 bytes.")
        }
        self.daemonID = daemonID
        self.daemonPeerID = daemonID.p2pHexString
        self.oneTimeSecret = oneTimeSecret
        self.hostNameHint = hostNameHint
        self.relayHints = relayHints
    }

    /// Encodes the pairing key as a single copy-pasteable Bech32 `aftadmin1...` string.
    public func encodedKey() -> String {
        var payload = Data(capacity: Self.payloadByteCount)
        payload.append(Self.payloadVersion)
        payload.append(daemonID)
        payload.append(oneTimeSecret)
        return Bech32.encode(hrp: Self.bech32HRP, data: payload)
    }

    /// Encodes the pairing key as an `aftertalk://admin/<aftadmin1...>` deep-link URI.
    public func encodedURI() -> String {
        var uri = "aftertalk://admin/\(encodedKey())"
        var queryItems: [String] = []
        // `urlQueryAllowed` keeps the characters that separate query items (RFC 3986 section 3.4).
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+;"))
        if let name = hostNameHint?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
           let escaped = name.addingPercentEncoding(withAllowedCharacters: allowed) {
            queryItems.append("name=\(escaped)")
        }
        for relay in relayHints {
            if let escaped = relay.addingPercentEncoding(withAllowedCharacters: allowed) {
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
        let daemonID = decoded.data.subdata(in: 1..<33)
        let secret = decoded.data.subdata(in: 33..<65)
        return try AdminPairingKey(
            daemonID: daemonID,
            oneTimeSecret: secret,
            hostNameHint: hostNameHint,
            relayHints: relayHints
        )
    }
}

// MARK: - Pairing Result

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
        let secret = randomBytes(count: 32)
        let secretHashHex = sha256Hex(secret)
        let now = Date()
        let expiresAt = now.addingTimeInterval(TimeInterval(max(30, ttlSeconds)))

        let pairingKey = try AdminPairingKey(
            daemonID: daemonIdentity.keys.publicKeys.id,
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

    /// Verifies a client's pairing proof against `config.remoteManagement.pendingInvites`,
    /// **immediately burns** the matched single-use invite, and adds or updates the client in
    /// `config.remoteManagement.authorizedAdmins`.
    ///
    /// The admin handshake has already verified that the client holds the keys behind `clientID`.
    ///
    /// - Parameter transcriptHash: ``AdminHandshakeCrypto/transcriptHash(hello:challenge:)`` of the
    ///   connection. It ties the proof to one connection to one daemon.
    static func verifyAndConsumePairing(
        clientID: Data,
        clientLabel: String,
        pairingProof: Data,
        transcriptHash: Data,
        daemonIdentity: NodeIdentity,
        config: inout DaemonConfig,
        now: Date = Date()
    ) throws -> AdminPairingResult {
        guard config.remoteManagement.enabled else {
            throw DaemonError.unauthorized("Remote Management is disabled on this daemon.")
        }

        // Purge expired invites before matching.
        config.remoteManagement.pendingInvites.removeAll { $0.isExpired(at: now) }

        // 1. Find the invite whose key produces the RFC 2104 proof. The client does not say which
        //    invite it is for, because that hash is also the HMAC key.
        guard let matchIdx = config.remoteManagement.pendingInvites.firstIndex(where: { invite in
            guard let secretHash = Data(p2pHexString: invite.secretHashHex), secretHash.count == 32 else { return false }
            return constantTimeEqual(
                Self.pairingProof(
                    secretHash: secretHash, clientID: clientID, daemonID: daemonIdentity.keys.publicKeys.id,
                    transcriptHash: transcriptHash
                ),
                pairingProof
            )
        }) else {
            throw DaemonError.unauthorized("Invalid, expired, or already-used admin pairing key.")
        }

        // 2. Burn the one-time invite immediately before granting authorization.
        let consumedInvite = config.remoteManagement.pendingInvites.remove(at: matchIdx)

        // 3. Record (or upgrade) the client in `authorizedAdmins`.
        let canonicalPeerCode = NodeIdentity.peerCode(for: clientID)
        let ownLabel = displayLabel(clientLabel)
        let label = !ownLabel.isEmpty
            ? ownLabel
            : (!consumedInvite.label.isEmpty ? consumedInvite.label : "Admin Client")

        let authorized: AuthorizedAdminKey
        if let existingIdx = indexOfClient(peerID: clientID.p2pHexString, in: config) {
            var updated = config.remoteManagement.authorizedAdmins[existingIdx]
            updated.peerID = canonicalPeerCode
            updated.fingerprint = NodeIdentity.fingerprint(for: clientID)
            updated.label = label
            updated.role = consumedInvite.role
            updated.lastSeenAt = now
            config.remoteManagement.authorizedAdmins[existingIdx] = updated
            authorized = updated
        } else {
            authorized = AuthorizedAdminKey(
                peerID: canonicalPeerCode,
                fingerprint: NodeIdentity.fingerprint(for: clientID),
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

    /// The label that a client chose for itself, fit for the list of keys: one short line without control
    /// characters, which could hide its row or make it look like another.
    private static func displayLabel(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).sanitizedForDisplay().unicodeScalars.prefix(64))
    }

    /// Looks up the authorized ``AdminRole`` of a client by its peer code or peer ID.
    public static func roleForClient(peerID: String, in config: DaemonConfig) -> AdminRole? {
        indexOfClient(peerID: peerID, in: config).map { config.remoteManagement.authorizedAdmins[$0].role }
    }

    /// Where the paired key of a client is in `authorizedAdmins`.
    static func indexOfClient(peerID: String, in config: DaemonConfig) -> Int? {
        guard let wanted = try? NodeIdentity.parsePeerReference(peerID).peerID else { return nil }
        return config.remoteManagement.authorizedAdmins.firstIndex {
            (try? NodeIdentity.parsePeerReference($0.peerID).peerID) == wanted
        }
    }

    /// Computes the pairing proof
    /// `HMAC-SHA256(key: secretHash, message: clientID || daemonID || transcriptHash)` (RFC 2104).
    /// Every field has 32 bytes.
    ///
    /// The key is the hash of the one-time secret because that is all the daemon stores, so the
    /// client never has to send the secret for the daemon to check it.
    static func pairingProof(secretHash: Data, clientID: Data, daemonID: Data, transcriptHash: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(
            for: clientID + daemonID + transcriptHash, using: SymmetricKey(data: secretHash)
        ))
    }

    /// Proof that an offer comes from somebody who holds an invite: the pairing proof with
    /// `SHA-256("aftertalk.admin-offer.v3" || SDP)` in place of the transcript hash.
    static func offerProof(secretHash: Data, clientID: Data, daemonID: Data, sdp: String) -> Data {
        let offerHash = Data(SHA256.hash(data: Data("aftertalk.admin-offer.v3".utf8) + Data(sdp.utf8)))
        return pairingProof(secretHash: secretHash, clientID: clientID, daemonID: daemonID, transcriptHash: offerHash)
    }

    /// The role of the open invite whose ``offerProof(secretHash:clientID:daemonID:sdp:)`` is `proof`.
    static func roleOfInvite(
        _ proof: Data, clientID: Data, daemonID: Data, sdp: String, in config: DaemonConfig, now: Date = Date()
    ) -> AdminRole? {
        guard config.remoteManagement.enabled else { return nil }
        return config.remoteManagement.pendingInvites.first { invite in
            guard !invite.isExpired(at: now),
                  let secretHash = Data(p2pHexString: invite.secretHashHex), secretHash.count == 32 else { return false }
            return constantTimeEqual(
                offerProof(secretHash: secretHash, clientID: clientID, daemonID: daemonID, sdp: sdp), proof
            )
        }?.role
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func randomBytes(count: Int) -> Data {
        let key = SymmetricKey(size: SymmetricKeySize(bitCount: count * 8))
        return key.withUnsafeBytes { Data($0) }
    }
}

#endif
