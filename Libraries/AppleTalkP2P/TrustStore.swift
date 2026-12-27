// TrustStore.swift
// AppleTalkP2P
//
// Persistent pairwise trust store: Trusted Peers, Pending Requests (incoming & outgoing),
// Blocked Peers, One-Time Invite Tokens, per-peer permissions, and per-share AFP ACL overrides.

#if !os(WASI)

public import Foundation
public import AFPServer
public import AppleTalkRouter

// MARK: - Visibility & Privacy Policies

/// How this node appears in the optional public Nostr discovery directory.
public enum PeerVisibility: String, Codable, CaseIterable, Sendable {
    /// Non-discoverable in the public Directory, while staying fully active for Peer Codes,
    /// One-Time Invite Links, and existing Trusted Peers.
    case unlisted = "unlisted"
    /// Publishes a signed presence card to Directory; strangers must request approval.
    case discoverable = "discoverable"
    /// Publishes a signed presence card marked open; anyone can connect as a restricted Guest.
    case publicOpen = "public"

    public var displayLabel: String {
        switch self {
        case .unlisted: return "Unlisted"
        case .discoverable: return "Discoverable"
        case .publicOpen: return "Public"
        }
    }

    public var detailDescription: String {
        switch self {
        case .unlisted:
            return "Hidden from the public Directory. Active for Peer Codes, Invite Links, and Trusted Peers."
        case .discoverable:
            return "Listed in the Directory. Incoming requests require your approval before connecting."
        case .publicOpen:
            return "Listed in the Directory as open. Guests can connect to public read-only shares immediately."
        }
    }
}

/// Who may send incoming Trust Requests to this node.
public enum RequestPrivacyPolicy: String, Codable, CaseIterable, Sendable {
    case directoryAndCodes = "directory_and_codes"
    case codesAndInvitesOnly = "codes_only"
    case paused = "paused"

    public var displayLabel: String {
        switch self {
        case .directoryAndCodes: return "Directory & Peer Codes"
        case .codesAndInvitesOnly: return "Peer Codes & Invite Links Only"
        case .paused: return "Paused"
        }
    }
}

// MARK: - Per-Peer Permissions & Connection State

public struct PeerPermissions: Codable, Equatable, Sendable {
    public var allowAppleShare: Bool
    public var allowPrinting: Bool
    /// When true, attaches this peer dynamically to `AppleTalkRouter` so local Classic Macs can see them.
    public var allowRouterBridge: Bool
    /// Explicit opt-in Hub Mode (default false: never transit-bridges Peer A <-> Peer B!).
    public var allowPeerToPeerTransit: Bool

    public init(
        allowAppleShare: Bool = true,
        allowPrinting: Bool = false,
        allowRouterBridge: Bool = false,
        allowPeerToPeerTransit: Bool = false
    ) {
        self.allowAppleShare = allowAppleShare
        self.allowPrinting = allowPrinting
        self.allowRouterBridge = allowRouterBridge
        self.allowPeerToPeerTransit = allowPeerToPeerTransit
    }

    public static let defaultTrusted = PeerPermissions(
        allowAppleShare: true,
        allowPrinting: false,
        allowRouterBridge: false,
        allowPeerToPeerTransit: false
    )

    public static let publicGuest = PeerPermissions(
        allowAppleShare: true,
        allowPrinting: false,
        allowRouterBridge: false,
        allowPeerToPeerTransit: false
    )

    public func toRouterPolicy(allowedZones: [String]? = nil, isPublicGuest: Bool = false) -> PortForwardingPolicy {
        if isPublicGuest {
            return .publicGuest(
                allowAppleShare: allowAppleShare,
                allowPrinting: allowPrinting,
                allowedZones: allowedZones
            )
        }
        return .trustedPeer(
            allowAppleShare: allowAppleShare,
            allowPrinting: allowPrinting,
            allowLocalLANBridge: allowRouterBridge,
            allowPeerToPeerTransit: allowPeerToPeerTransit,
            allowedZones: allowedZones
        )
    }
}

public enum PeerConnectionState: Equatable, Sendable {
    case offline
    case connecting
    case connectedDirect(latencyMs: Int?)
    case connectedRelayed(latencyMs: Int?)
    case natBlockedTurnNeeded

    public var isConnected: Bool {
        switch self {
        case .connectedDirect, .connectedRelayed: return true
        default: return false
        }
    }

    public var displayLabel: String {
        switch self {
        case .offline: return "Offline"
        case .connecting: return "Connecting..."
        case .connectedDirect(let ms):
            return ms.map { "Connected · Direct (\($0) ms)" } ?? "Connected · Direct"
        case .connectedRelayed(let ms):
            return ms.map { "Connected · Relayed (\($0) ms)" } ?? "Connected · Relayed"
        case .natBlockedTurnNeeded:
            return "NAT blocked — configure TURN relay"
        }
    }
}

// MARK: - Records

public struct TrustedPeerRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String { peerID }
    /// Lowercase 64-char hex Ed25519 public key.
    public let peerID: String
    /// Lowercase 64-char hex X25519 encryption public key (for sealed signaling & pairwise ECDH).
    public var encryptionPublicKeyHex: String
    public var displayName: String
    public var zoneName: String
    public var note: String
    public var permissions: PeerPermissions
    /// Per-share access overrides keyed by shared folder / volume name.
    public var shareOverrides: [String: AFPShareAccessLevel]
    public var approvedAt: Date
    public var lastSeenAt: Date?

    public var fingerprint: String { NodeIdentity.fingerprint(forPeerID: peerID) }

    public init(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String = "",
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted,
        shareOverrides: [String: AFPShareAccessLevel] = [:],
        approvedAt: Date = Date(),
        lastSeenAt: Date? = nil
    ) {
        self.peerID = peerID.lowercased()
        self.encryptionPublicKeyHex = encryptionPublicKeyHex.lowercased()
        self.displayName = displayName
        self.zoneName = zoneName
        self.note = note
        self.permissions = permissions
        self.shareOverrides = shareOverrides
        self.approvedAt = approvedAt
        self.lastSeenAt = lastSeenAt
    }
}

public enum TrustRequestDirection: String, Codable, Sendable {
    case incoming
    case outgoing
}

public struct PendingTrustRequest: Identifiable, Codable, Equatable, Sendable {
    public var id: String { "\(direction.rawValue):\(peerID)" }
    public let direction: TrustRequestDirection
    public let peerID: String
    public var encryptionPublicKeyHex: String
    public var displayName: String
    public var zoneName: String
    public var note: String
    public var requestedAt: Date
    public var draftPermissions: PeerPermissions
    public var inviteToken: String?

    public var fingerprint: String { NodeIdentity.fingerprint(forPeerID: peerID) }

    public init(
        direction: TrustRequestDirection,
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String = "",
        note: String = "",
        requestedAt: Date = Date(),
        draftPermissions: PeerPermissions = .defaultTrusted,
        inviteToken: String? = nil
    ) {
        self.direction = direction
        self.peerID = peerID.lowercased()
        self.encryptionPublicKeyHex = encryptionPublicKeyHex.lowercased()
        self.displayName = displayName
        self.zoneName = zoneName
        self.note = note
        self.requestedAt = requestedAt
        self.draftPermissions = draftPermissions
        self.inviteToken = inviteToken
    }
}

public struct BlockedPeerRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String { peerID }
    public let peerID: String
    public var displayName: String
    public var blockedAt: Date

    public var fingerprint: String { NodeIdentity.fingerprint(forPeerID: peerID) }

    public init(peerID: String, displayName: String = "", blockedAt: Date = Date()) {
        self.peerID = peerID.lowercased()
        self.displayName = displayName
        self.blockedAt = blockedAt
    }
}

public struct OneTimeInviteToken: Identifiable, Codable, Equatable, Sendable {
    public var id: String { token }
    public let token: String
    public var presetPermissions: PeerPermissions
    public var presetShareOverrides: [String: AFPShareAccessLevel]
    public let createdAt: Date
    public let expiresAt: Date

    public init(
        token: String,
        presetPermissions: PeerPermissions = .defaultTrusted,
        presetShareOverrides: [String: AFPShareAccessLevel] = [:],
        createdAt: Date = Date(),
        expiresAt: Date
    ) {
        self.token = token
        self.presetPermissions = presetPermissions
        self.presetShareOverrides = presetShareOverrides
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        now >= expiresAt
    }
}

/// Live signed presence card discovered on the public Directory topic (never contains IP/SDP).
public struct DirectoryPeerCard: Identifiable, Codable, Equatable, Sendable {
    public var id: String { peerID }
    public let peerID: String
    public let encryptionPublicKeyHex: String
    public let displayName: String
    public let zoneName: String
    public let note: String
    /// `"approval"` or `"public"`
    public let accessMode: String
    public let services: [String]
    public let seenAt: Date

    public var isPublicOpen: Bool { accessMode == "public" }
    public var fingerprint: String { NodeIdentity.fingerprint(forPeerID: peerID) }

    public init(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String,
        note: String = "",
        accessMode: String = "approval",
        services: [String] = [],
        seenAt: Date = Date()
    ) {
        self.peerID = peerID.lowercased()
        self.encryptionPublicKeyHex = encryptionPublicKeyHex.lowercased()
        self.displayName = displayName
        self.zoneName = zoneName
        self.note = note
        self.accessMode = accessMode
        self.services = services
        self.seenAt = seenAt
    }
}

// MARK: - Incoming Request Outcome

public enum IncomingRequestDisposition: Equatable, Sendable {
    case queued(PendingTrustRequest)
    case autoApprovedByInvite(TrustedPeerRecord)
    case alreadyTrusted(TrustedPeerRecord)
    case ignored(reason: String)
}

// MARK: - TrustStore

public final class TrustStore: @unchecked Sendable {
    private struct PersistedState: Codable {
        var version: Int = 1
        var trustedPeers: [TrustedPeerRecord] = []
        var pendingRequests: [PendingTrustRequest] = []
        var blockedPeers: [BlockedPeerRecord] = []
        var inviteTokens: [OneTimeInviteToken] = []
        var ignoredCooldownUntil: [String: Date] = [:]
    }

    private let lock = NSLock()
    private let storageURL: URL?
    private var state = PersistedState()

    public static var defaultStorageURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("aftertalk", isDirectory: true)
            .appendingPathComponent("p2p_trust.json")
    }

    public init(storageURL: URL? = defaultStorageURL) {
        self.storageURL = storageURL
        load()
    }

    // MARK: - Queries

    public var trustedPeers: [TrustedPeerRecord] {
        lock.withLock { state.trustedPeers }
    }

    public var incomingRequests: [PendingTrustRequest] {
        lock.withLock { state.pendingRequests.filter { $0.direction == .incoming } }
    }

    public var outgoingRequests: [PendingTrustRequest] {
        lock.withLock { state.pendingRequests.filter { $0.direction == .outgoing } }
    }

    public var blockedPeers: [BlockedPeerRecord] {
        lock.withLock { state.blockedPeers }
    }

    public var activeInviteTokens: [OneTimeInviteToken] {
        let now = Date()
        return lock.withLock { state.inviteTokens.filter { !$0.isExpired(at: now) } }
    }

    public func trustedPeer(for peerID: String) -> TrustedPeerRecord? {
        let key = peerID.lowercased()
        return lock.withLock { state.trustedPeers.first { $0.peerID == key } }
    }

    public func isTrusted(_ peerID: String) -> Bool {
        trustedPeer(for: peerID) != nil
    }

    public func isBlocked(_ peerID: String) -> Bool {
        let key = peerID.lowercased()
        return lock.withLock { state.blockedPeers.contains { $0.peerID == key } }
    }

    // MARK: - One-Time Invite Tokens

    @discardableResult
    public func createOneTimeInvite(
        permissions: PeerPermissions = .defaultTrusted,
        shareOverrides: [String: AFPShareAccessLevel] = [:],
        expiresIn: TimeInterval = 7 * 24 * 3600
    ) -> OneTimeInviteToken {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        let tokenStr = Data(bytes).p2pHexString
        let now = Date()
        let token = OneTimeInviteToken(
            token: tokenStr,
            presetPermissions: permissions,
            presetShareOverrides: shareOverrides,
            createdAt: now,
            expiresAt: now.addingTimeInterval(expiresIn)
        )
        lock.withLock {
            state.inviteTokens.removeAll { $0.isExpired(at: now) }
            state.inviteTokens.append(token)
            persistLocked()
        }
        return token
    }

    // MARK: - Trust Request Lifecycle

    public func recordOutgoingRequest(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String = "",
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted,
        inviteToken: String? = nil
    ) -> PendingTrustRequest {
        let key = peerID.lowercased()
        return lock.withLock {
            state.pendingRequests.removeAll { $0.peerID == key && $0.direction == .outgoing }
            let req = PendingTrustRequest(
                direction: .outgoing,
                peerID: key,
                encryptionPublicKeyHex: encryptionPublicKeyHex,
                displayName: displayName,
                zoneName: zoneName,
                note: note,
                requestedAt: Date(),
                draftPermissions: permissions,
                inviteToken: inviteToken
            )
            state.pendingRequests.insert(req, at: 0)
            persistLocked()
            return req
        }
    }

    public func cancelOutgoingRequest(peerID: String) {
        let key = peerID.lowercased()
        lock.withLock {
            state.pendingRequests.removeAll { $0.peerID == key && $0.direction == .outgoing }
            persistLocked()
        }
    }

    /// Process an incoming signed Trust Request, enforcing blocklist, 24h ignore cooldown,
    /// privacy policy, and one-time invite auto-approval.
    public func recordIncomingRequest(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String,
        note: String,
        inviteToken: String?,
        privacyPolicy: RequestPrivacyPolicy,
        now: Date = Date()
    ) -> IncomingRequestDisposition {
        let key = peerID.lowercased()
        return lock.withLock {
            if state.blockedPeers.contains(where: { $0.peerID == key }) {
                return .ignored(reason: "Peer is blocked.")
            }
            if let existing = state.trustedPeers.first(where: { $0.peerID == key }) {
                return .alreadyTrusted(existing)
            }
            if let until = state.ignoredCooldownUntil[key], now < until {
                return .ignored(reason: "Peer is in 24h ignore cooldown.")
            }

            // Check valid single-use invite token -> auto-approve!
            state.inviteTokens.removeAll { $0.isExpired(at: now) }
            if let supplied = inviteToken,
               let idx = state.inviteTokens.firstIndex(where: { $0.token == supplied }) {
                let consumed = state.inviteTokens.remove(at: idx)
                state.pendingRequests.removeAll { $0.peerID == key }
                let peer = TrustedPeerRecord(
                    peerID: key,
                    encryptionPublicKeyHex: encryptionPublicKeyHex,
                    displayName: displayName.isEmpty ? NodeIdentity.fingerprint(forPeerID: key) : displayName,
                    zoneName: zoneName,
                    note: note,
                    permissions: consumed.presetPermissions,
                    shareOverrides: consumed.presetShareOverrides,
                    approvedAt: now,
                    lastSeenAt: now
                )
                state.trustedPeers.insert(peer, at: 0)
                persistLocked()
                return .autoApprovedByInvite(peer)
            }

            // Mutual request shortcut: if we already sent an outgoing request to this peer, auto-approve!
            if let outIdx = state.pendingRequests.firstIndex(where: { $0.peerID == key && $0.direction == .outgoing }) {
                let outgoing = state.pendingRequests.remove(at: outIdx)
                let peer = TrustedPeerRecord(
                    peerID: key,
                    encryptionPublicKeyHex: encryptionPublicKeyHex,
                    displayName: displayName.isEmpty ? outgoing.displayName : displayName,
                    zoneName: zoneName.isEmpty ? outgoing.zoneName : zoneName,
                    note: note,
                    permissions: outgoing.draftPermissions,
                    approvedAt: now,
                    lastSeenAt: now
                )
                state.trustedPeers.insert(peer, at: 0)
                persistLocked()
                return .autoApprovedByInvite(peer)
            }

            if privacyPolicy == .paused {
                return .ignored(reason: "Incoming requests are paused.")
            }

            // Deduplicate: at most 1 pending incoming request per pubkey
            if let existingIdx = state.pendingRequests.firstIndex(where: { $0.peerID == key && $0.direction == .incoming }) {
                var updated = state.pendingRequests[existingIdx]
                updated.displayName = displayName.isEmpty ? updated.displayName : displayName
                updated.zoneName = zoneName.isEmpty ? updated.zoneName : zoneName
                updated.note = note.isEmpty ? updated.note : note
                updated.encryptionPublicKeyHex = encryptionPublicKeyHex.lowercased()
                state.pendingRequests[existingIdx] = updated
                persistLocked()
                return .queued(updated)
            }

            let req = PendingTrustRequest(
                direction: .incoming,
                peerID: key,
                encryptionPublicKeyHex: encryptionPublicKeyHex,
                displayName: displayName.isEmpty ? NodeIdentity.fingerprint(forPeerID: key) : displayName,
                zoneName: zoneName,
                note: note,
                requestedAt: now,
                draftPermissions: .defaultTrusted,
                inviteToken: inviteToken
            )
            state.pendingRequests.insert(req, at: 0)
            persistLocked()
            return .queued(req)
        }
    }

    @discardableResult
    public func approveIncoming(
        peerID: String,
        permissions: PeerPermissions? = nil,
        shareOverrides: [String: AFPShareAccessLevel] = [:]
    ) -> TrustedPeerRecord? {
        let key = peerID.lowercased()
        return lock.withLock {
            guard let idx = state.pendingRequests.firstIndex(where: { $0.peerID == key && $0.direction == .incoming }) else {
                return state.trustedPeers.first { $0.peerID == key }
            }
            let req = state.pendingRequests.remove(at: idx)
            state.pendingRequests.removeAll { $0.peerID == key }
            state.blockedPeers.removeAll { $0.peerID == key }
            state.ignoredCooldownUntil.removeValue(forKey: key)
            let record = TrustedPeerRecord(
                peerID: key,
                encryptionPublicKeyHex: req.encryptionPublicKeyHex,
                displayName: req.displayName,
                zoneName: req.zoneName,
                note: req.note,
                permissions: permissions ?? req.draftPermissions,
                shareOverrides: shareOverrides,
                approvedAt: Date(),
                lastSeenAt: Date()
            )
            state.trustedPeers.insert(record, at: 0)
            persistLocked()
            return record
        }
    }

    /// Called when a peer we sent an outgoing request to sends back `trust_accepted`.
    @discardableResult
    public func markOutgoingAccepted(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String
    ) -> TrustedPeerRecord? {
        let key = peerID.lowercased()
        return lock.withLock {
            if let existing = state.trustedPeers.first(where: { $0.peerID == key }) {
                return existing
            }
            guard let idx = state.pendingRequests.firstIndex(where: { $0.peerID == key && $0.direction == .outgoing }) else {
                return nil
            }
            let req = state.pendingRequests.remove(at: idx)
            let record = TrustedPeerRecord(
                peerID: key,
                encryptionPublicKeyHex: encryptionPublicKeyHex.isEmpty ? req.encryptionPublicKeyHex : encryptionPublicKeyHex,
                displayName: displayName.isEmpty ? req.displayName : displayName,
                zoneName: zoneName.isEmpty ? req.zoneName : zoneName,
                note: req.note,
                permissions: req.draftPermissions,
                approvedAt: Date(),
                lastSeenAt: Date()
            )
            state.trustedPeers.insert(record, at: 0)
            persistLocked()
            return record
        }
    }

    public func ignoreIncoming(peerID: String, cooldown: TimeInterval = 24 * 3600) {
        let key = peerID.lowercased()
        lock.withLock {
            state.pendingRequests.removeAll { $0.peerID == key && $0.direction == .incoming }
            state.ignoredCooldownUntil[key] = Date().addingTimeInterval(cooldown)
            persistLocked()
        }
    }

    public func removeTrustedPeer(peerID: String) {
        let key = peerID.lowercased()
        lock.withLock {
            state.trustedPeers.removeAll { $0.peerID == key }
            persistLocked()
        }
    }

    public func blockPeer(peerID: String, displayName: String = "") {
        let key = peerID.lowercased()
        lock.withLock {
            let knownName = displayName.isEmpty
                ? (state.trustedPeers.first(where: { $0.peerID == key })?.displayName
                   ?? state.pendingRequests.first(where: { $0.peerID == key })?.displayName
                   ?? "")
                : displayName
            state.trustedPeers.removeAll { $0.peerID == key }
            state.pendingRequests.removeAll { $0.peerID == key }
            if !state.blockedPeers.contains(where: { $0.peerID == key }) {
                state.blockedPeers.insert(BlockedPeerRecord(peerID: key, displayName: knownName), at: 0)
            }
            persistLocked()
        }
    }

    public func unblockPeer(peerID: String) {
        let key = peerID.lowercased()
        lock.withLock {
            state.blockedPeers.removeAll { $0.peerID == key }
            state.ignoredCooldownUntil.removeValue(forKey: key)
            persistLocked()
        }
    }

    public func updatePermissions(peerID: String, _ mutate: (inout PeerPermissions) -> Void) {
        let key = peerID.lowercased()
        lock.withLock {
            guard let idx = state.trustedPeers.firstIndex(where: { $0.peerID == key }) else { return }
            mutate(&state.trustedPeers[idx].permissions)
            persistLocked()
        }
    }

    public func setShareOverride(peerID: String, shareName: String, level: AFPShareAccessLevel?) {
        let key = peerID.lowercased()
        lock.withLock {
            guard let idx = state.trustedPeers.firstIndex(where: { $0.peerID == key }) else { return }
            if let level {
                state.trustedPeers[idx].shareOverrides[shareName] = level
            } else {
                state.trustedPeers[idx].shareOverrides.removeValue(forKey: shareName)
            }
            persistLocked()
        }
    }

    public func touchLastSeen(peerID: String, displayName: String? = nil, zoneName: String? = nil) {
        let key = peerID.lowercased()
        lock.withLock {
            guard let idx = state.trustedPeers.firstIndex(where: { $0.peerID == key }) else { return }
            state.trustedPeers[idx].lastSeenAt = Date()
            if let displayName, !displayName.isEmpty { state.trustedPeers[idx].displayName = displayName }
            if let zoneName, !zoneName.isEmpty { state.trustedPeers[idx].zoneName = zoneName }
            persistLocked()
        }
    }

    /// Resolve effective AppleShare access for a P2P peer on a given share name.
    public func effectiveShareAccess(
        origin: AFPSessionOrigin,
        shareName: String,
        defaultAudience: AFPP2PAudience,
        volumeReadOnly: Bool
    ) -> AFPShareAccessLevel {
        switch origin {
        case .localLAN:
            return volumeReadOnly ? .readOnly : .readWrite
        case .p2pTrusted(let peerID, _):
            guard let peer = trustedPeer(for: peerID), peer.permissions.allowAppleShare else {
                return .hidden
            }
            let base: AFPShareAccessLevel
            if let override = peer.shareOverrides[shareName] {
                base = override
            } else {
                switch defaultAudience {
                case .localLANOnly: base = .hidden
                case .trustedReadOnly, .publicReadOnly: base = .readOnly
                case .trustedReadWrite: base = .readWrite
                }
            }
            return (base == .readWrite && volumeReadOnly) ? .readOnly : base
        case .p2pPublicGuest(let peerID, _):
            if isBlocked(peerID) { return .hidden }
            return (defaultAudience == .publicReadOnly) ? .readOnly : .hidden
        }
    }

    // MARK: - Persistence

    private func load() {
        guard let url = storageURL,
              FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            return
        }
        state = decoded
    }

    private func persistLocked() {
        guard let url = storageURL else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(state) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

#endif
