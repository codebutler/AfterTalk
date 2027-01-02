// TrustStore.swift
// AppleTalkP2P
//
// Persistent pairwise trust store: Trusted Peers, Pending Requests (incoming & outgoing),
// Blocked Peers, One-Time Invite Tokens, per-peer permissions, and per-share AFP ACL overrides.

public import Foundation
public import AFPServer
public import AppleTalkRouter
#if !os(WASI)
public import HybridCrypto
#endif
import Logging
import Utilities

private let trustLogger = Logger(label: "com.codebutler.aftertalk.p2p.trust")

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
}

/// Who may send incoming Trust Requests to this node. `.codesAndInvitesOnly` also keeps the node
/// out of the Directory (``P2PNodeConfig/effectiveVisibility``), because a peer code holds nothing
/// but the peer ID that a Directory card shows.
public enum RequestPrivacyPolicy: String, Codable, CaseIterable, Sendable {
    case directoryAndCodes = "directory_and_codes"
    case codesAndInvitesOnly = "codes_only"
    case paused = "paused"

    public var displayLabel: String {
        switch self {
        case .directoryAndCodes: return "Directory, peer codes, and invite links"
        case .codesAndInvitesOnly: return "Only peer codes and invite links"
        case .paused: return "Paused"
        }
    }
}

/// A setting that tools and service files write as one of a few words.
public protocol PeerSettingWord: RawRepresentable, CaseIterable where RawValue == String {}
extension PeerVisibility: PeerSettingWord {}
extension RequestPrivacyPolicy: PeerSettingWord {}

extension PeerSettingWord {
    /// The value that `word` stands for, or `nil` when none is given. Any other word is an error:
    /// ignoring it would leave the computer more open than the person asked for.
    public static func setting(_ word: String?, named name: String) throws -> Self? {
        guard let word else { return nil }
        guard let value = Self(rawValue: word.lowercased()) else {
            let words = allCases.map { "'\($0.rawValue)'" }.joined(separator: ", ")
            throw PeerSettingError(message: "'\(name)' must be one of \(words), not '\(word)'.")
        }
        return value
    }
}

/// A word that a peer setting does not know.
public struct PeerSettingError: LocalizedError, CustomStringConvertible, Equatable {
    public let message: String
    public var errorDescription: String? { message }
    public var description: String { message }
}

// MARK: - Per-Peer Permissions & Connection State

/// What a trusted peer may use.
public struct PeerPermissions: Codable, Equatable, Sendable {
    public var allowAppleShare: Bool
    public var allowPrinting: Bool
    /// When true, attaches this peer dynamically to `AppleTalkRouter` so local Classic Macs can see them.
    /// P2P peers are always pairwise-isolated from other P2P peers and AURP tunnels at the router layer.
    public var allowRouterBridge: Bool

    public init(
        allowAppleShare: Bool = true,
        allowPrinting: Bool = false,
        allowRouterBridge: Bool = false
    ) {
        self.allowAppleShare = allowAppleShare
        self.allowPrinting = allowPrinting
        self.allowRouterBridge = allowRouterBridge
    }

    public static let defaultTrusted = PeerPermissions(
        allowAppleShare: true,
        allowPrinting: false,
        allowRouterBridge: false
    )

    public static let publicGuest = PeerPermissions(
        allowAppleShare: true,
        allowPrinting: false,
        allowRouterBridge: false
    )

    public func toRouterPolicy(isPublicGuest: Bool = false) -> PortForwardingPolicy {
        if isPublicGuest {
            return .publicGuest(
                allowAppleShare: allowAppleShare,
                allowPrinting: allowPrinting
            )
        }
        return .trustedPeer(
            allowAppleShare: allowAppleShare,
            allowPrinting: allowPrinting,
            allowLocalLANBridge: allowRouterBridge
        )
    }
}

/// How far the connection to a peer has come.
public enum PeerConnectionState: Equatable, Sendable {
    case offline
    case connecting
    case connectedDirect(latencyMs: Int?)
    case connectedRelayed(latencyMs: Int?)
    case natBlockedTurnNeeded
    /// The peer is on another protocol version (`docs/P2P_PROTOCOL.md` §3.0).
    case incompatible(P2PVersionProblem)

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
            return ms.map { "Connected, Direct (\($0) ms)" } ?? "Connected, Direct"
        case .connectedRelayed(let ms):
            return ms.map { "Connected, Relayed (\($0) ms)" } ?? "Connected, Relayed"
        case .natBlockedTurnNeeded:
            return "NAT blocked — configure TURN relay"
        case .incompatible: return "Incompatible"
        }
    }
}

// MARK: - Records

/// A saved peer that the person trusts.
public struct TrustedPeerRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String { peerID }
    /// 64 lowercase hex digits, see `NodeIdentity.peerID`.
    public let peerID: String
    public var displayName: String
    public var zoneName: String
    public var note: String
    public var permissions: PeerPermissions
    /// Per-share access overrides keyed by shared folder / volume name.
    public var shareOverrides: [String: AFPShareAccessLevel]
    public var approvedAt: Date
    public var lastSeenAt: Date?
    /// See ``PendingTrustRequest/answerToken``.
    public var answerToken: String?
    /// The peer's ID in the chat Lobby, once it told us (`docs/P2P_PROTOCOL.md` §11.1).
    public var lobbyID: Data?

    public var fingerprint: String { NodeIdentity.fingerprint(forPeerID: peerID) }

    public init(
        peerID: String,
        displayName: String,
        zoneName: String = "",
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted,
        shareOverrides: [String: AFPShareAccessLevel] = [:],
        approvedAt: Date = Date(),
        lastSeenAt: Date? = nil,
        answerToken: String? = nil
    ) {
        self.answerToken = answerToken
        self.peerID = peerID.lowercased()
        self.displayName = displayName
        self.zoneName = zoneName
        self.note = note
        self.permissions = permissions
        self.shareOverrides = shareOverrides
        self.approvedAt = approvedAt
        self.lastSeenAt = lastSeenAt
    }
}

/// Whether a trust request was received or sent.
public enum TrustRequestDirection: String, Codable, Sendable {
    case incoming
    case outgoing
}

/// A trust request that has not been answered yet.
public struct PendingTrustRequest: Identifiable, Codable, Equatable, Sendable {
    public var id: String { "\(direction.rawValue):\(peerID)" }
    /// Tells this request from an earlier or later one with the same `id`.
    var attempt: String { "\(id):\(requestedAt.timeIntervalSinceReferenceDate)" }
    public let direction: TrustRequestDirection
    public let peerID: String
    public var displayName: String
    public var zoneName: String
    public var note: String
    public var requestedAt: Date
    public var draftPermissions: PeerPermissions
    public var inviteToken: String?
    /// When an outgoing request was sent. Nil while it waits for the peer's keys or for a relay.
    public var sentAt: Date?
    /// Whether the peer of an outgoing request was picked from the public Directory.
    public var viaDirectory: Bool
    /// What an approval has to carry. The peer asked in the Lobby, where it did not learn our peer ID, so it
    /// can't know otherwise that the approval is an answer (`docs/P2P_PROTOCOL.md` §11.7).
    public var answerToken: String?
    /// True while a link made with a copied code is being set up. The user agreed to a visit, not to trust,
    /// so no message from the peer may turn this into a trusted peer.
    var isForVisit: Bool?

    /// Whether this is a request of the user's for lasting trust.
    var asksForTrust: Bool { direction == .outgoing && isForVisit != true }

    public var fingerprint: String { NodeIdentity.fingerprint(forPeerID: peerID) }

    /// Whether this outgoing request has not left yet, because the relays do not have the peer's keys
    /// or none is connected. It is sent as soon as that changes.
    public var isWaitingToBeSent: Bool { direction == .outgoing && sentAt == nil }

    public init(
        direction: TrustRequestDirection,
        peerID: String,
        displayName: String,
        zoneName: String = "",
        note: String = "",
        requestedAt: Date = Date(),
        draftPermissions: PeerPermissions = .defaultTrusted,
        inviteToken: String? = nil,
        viaDirectory: Bool = false,
        answerToken: String? = nil
    ) {
        self.answerToken = answerToken
        self.direction = direction
        self.peerID = peerID.lowercased()
        self.displayName = displayName
        self.zoneName = zoneName
        self.note = note
        self.requestedAt = requestedAt
        self.draftPermissions = draftPermissions
        self.inviteToken = inviteToken
        self.viaDirectory = viaDirectory
    }
}

/// A peer whose requests are ignored.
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

/// An invite that approves the first peer to use it, until it expires.
public struct OneTimeInviteToken: Identifiable, Codable, Equatable, Sendable {
    public var id: String { token }
    public let token: String
    public var presetPermissions: PeerPermissions
    public var presetShareOverrides: [String: AFPShareAccessLevel]
    public let createdAt: Date
    public let expiresAt: Date
    /// Whether it went out with a request in the Lobby (`docs/P2P_PROTOCOL.md` §11.7).
    var isOfLobby: Bool?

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
    public let displayName: String
    public let zoneName: String
    public let note: String
    /// `"approval"` or `"public"`
    public let accessMode: String
    public let services: [String]
    /// The peer's ``P2PProtocol/version``.
    public let protocolVersion: Int
    public let seenAt: Date

    /// Set if the peer is on another protocol version and cannot be reached.
    public var versionProblem: P2PVersionProblem? { P2PVersionProblem(peerVersion: protocolVersion) }
    public var isPublicOpen: Bool { accessMode == "public" }
    public var fingerprint: String { NodeIdentity.fingerprint(forPeerID: peerID) }

    public init(
        peerID: String,
        displayName: String,
        zoneName: String,
        note: String = "",
        accessMode: String = "approval",
        services: [String] = [],
        protocolVersion: Int = P2PProtocol.version,
        seenAt: Date = Date()
    ) {
        self.peerID = peerID.lowercased()
        self.displayName = displayName
        self.zoneName = zoneName
        self.note = note
        self.accessMode = accessMode
        self.services = services
        self.protocolVersion = protocolVersion
        self.seenAt = seenAt
    }
}

// MARK: - Incoming Request Outcome

/// What happened to a trust request when it arrived.
public enum IncomingRequestDisposition: Equatable, Sendable {
    case queued(PendingTrustRequest)
    case autoApprovedByInvite(TrustedPeerRecord)
    case alreadyTrusted(TrustedPeerRecord)
    case ignored(reason: String)
}

// MARK: - TrustStore

/// Saved peers, requests, blocks and invites of this node.
public final class TrustStore: @unchecked Sendable {
    private struct PersistedState: Codable {
        static let currentVersion = 2

        var version: Int = Self.currentVersion
        var trustedPeers: [TrustedPeerRecord] = []
        var pendingRequests: [PendingTrustRequest] = []
        var blockedPeers: [BlockedPeerRecord] = []
        var inviteTokens: [OneTimeInviteToken] = []
        var ignoredCooldownUntil: [String: Date] = [:]
        /// Newest inbox message handled per sender.
        var inboxMarks: [String: InboxMark] = [:]
        /// Public keys (`NodePublicKeys.bundle`) of trusted and requested peers. Empty in the
        /// browser, where the page's JavaScript keeps them.
        var peerKeys: [String: Data] = [:]
        /// The approval or revocation that a peer has not been sent yet, by peer ID (``TrustInboxKind``).
        /// Nil in files written before this existed.
        var unsentNotices: [String: String]?
    }

    /// The newest `timestamp` handled from one sender, with the digests of the messages of that second.
    private struct InboxMark: Codable {
        var timestamp: Int64
        var digests: [String]
    }

    /// Most requests waiting for a decision. When it is reached one is dropped.
    static let maxPendingIncomingRequests = 100
    /// Most senders remembered for replay detection.
    private static let maxInboxMarks = 2000

    private let lock = NSLock()
    let storageURL: URL?
    private var state = PersistedState()
    #if !os(WASI)
    /// Public keys of known peers. Those of trusted and requested peers are also in `state`.
    private var knownKeys: [String: NodePublicKeys] = [:]
    /// Most keys remembered of peers that are neither trusted nor requested.
    static let maxStrangerKeys = 1000
    #endif
    private var loadError: String?
    private var saveError: String?
    #if !os(WASI)
    /// The file `state` was last read from or written to.
    private var knownFile: FileStamp?
    /// What other processes changed since `takeOutsideChanges()` was called.
    private var outsideChanges = OutsideChanges()
    #endif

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

    /// Why the store on disk could not be read or written, or nil when it is up to date.
    public var lastStorageError: String? {
        lock.withLock { saveError ?? loadError }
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
        expiresIn: TimeInterval = 7 * 24 * 3600,
        isOfLobby: Bool = false
    ) -> OneTimeInviteToken {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        let tokenStr = Data(bytes).p2pHexString
        let now = Date()
        var token = OneTimeInviteToken(
            token: tokenStr,
            presetPermissions: permissions,
            presetShareOverrides: shareOverrides,
            createdAt: now,
            expiresAt: now.addingTimeInterval(expiresIn)
        )
        token.isOfLobby = isOfLobby ? true : nil
        change { [token] in
            state.inviteTokens.removeAll { $0.isExpired(at: now) }
            state.inviteTokens.append(token)
            persistLocked()
        }
        return token
    }

    /// - Returns: Whether that is new.
    func setLobbyID(_ id: Data, of peerID: String) -> Bool {
        change {
            guard let index = state.trustedPeers.firstIndex(where: { $0.peerID == peerID }),
                  state.trustedPeers[index].lobbyID != id else { return false }
            state.trustedPeers[index].lobbyID = id
            persistLocked()
            return true
        }
    }

    /// Whether an invite with this token was made here and is not used yet.
    func hasInvite(_ token: String, now: Date = Date()) -> Bool {
        lock.withLock { state.inviteTokens.contains { $0.token == token && !$0.isExpired(at: now) } }
    }

    /// An answer uses up the invite of a request in the Lobby, also if its sender is trusted already. Other invites
    /// stay for whom they make trusted: several people can get the same link. Returns whether something changed.
    private func useUpLocked(_ token: String?) -> Bool {
        guard let token, let index = state.inviteTokens.firstIndex(where: { $0.token == token && $0.isOfLobby == true })
        else { return false }
        state.inviteTokens.remove(at: index)
        return true
    }

    /// Takes back what was asked in the Lobby when trust in a peer ends. Nothing says which of the requests went to
    /// that peer, and its late answer must not make it trusted again.
    private func withdrawLobbyInvitesLocked() {
        state.inviteTokens.removeAll { $0.isOfLobby == true }
    }

    // MARK: - Inbox Replay Protection

    /// Whether ``markInboxMessageHandled(peerID:timestamp:digest:)`` would accept this message.
    func isNewInboxMessage(peerID: String, timestamp: Int64, digest: Data) -> Bool {
        lock.withLock { Self.isNew(timestamp, digest.p2pHexString, after: state.inboxMarks[peerID.lowercased()]) }
    }

    private static func isNew(_ timestamp: Int64, _ digest: String, after mark: InboxMark?) -> Bool {
        guard let mark, timestamp <= mark.timestamp else { return true }
        return timestamp == mark.timestamp && !mark.digests.contains(digest) && mark.digests.count < 16
    }

    /// Records a verified Trust Inbox message as handled.
    ///
    /// Relays keep inbox messages for a week and deliver them again at every start, so a message
    /// is handled only once, and never after a newer one from the same sender: an old
    /// `trust_revoked` must not undo a later approval.
    ///
    /// - Parameter isSaved: false for a message that changes nothing. It is remembered as well, but only
    ///   written to the file with the next real change.
    /// - Returns: false if the message was handled before or is older than the last handled one.
    public func markInboxMessageHandled(
        peerID: String, timestamp: Int64, digest: Data, isSaved: Bool = true
    ) -> Bool {
        let key = peerID.lowercased()
        let digest = digest.p2pHexString
        func mark() -> Bool {
            var marks = state.inboxMarks
            guard Self.isNew(timestamp, digest, after: marks[key]) else { return false }
            if marks[key]?.timestamp == timestamp {
                marks[key]?.digests.append(digest)
            } else {
                marks[key] = InboxMark(timestamp: timestamp, digests: [digest])
            }
            if marks.count > Self.maxInboxMarks {
                // Forget the oldest strangers first. Known peers stay.
                let known = Set(state.trustedPeers.map(\.peerID) + state.pendingRequests.map(\.peerID))
                let strangers = marks.filter { !known.contains($0.key) && $0.key != key }
                if let oldest = strangers.min(by: { $0.value.timestamp < $1.value.timestamp }) {
                    marks.removeValue(forKey: oldest.key)
                }
            }
            state.inboxMarks = marks
            if isSaved { persistLocked() }
            return true
        }
        return isSaved ? change(mark) : lock.withLock(mark)
    }

    #if !os(WASI)
    // MARK: - Public Keys

    /// The keys of a peer, if they are known. They always match its peer ID.
    public func publicKeys(for peerID: String) -> NodePublicKeys? {
        lock.withLock { knownKeys[peerID.lowercased()] }
    }

    /// Remembers the keys of a peer. They are saved for as long as the peer is trusted or requested.
    public func rememberKeys(_ keys: NodePublicKeys) {
        change {
            guard knownKeys.updateValue(keys, forKey: keys.peerID) == nil else { return }
            let contacts = contactIDsLocked()
            if contacts.contains(keys.peerID) {
                persistLocked()
            } else if knownKeys.count > contacts.count + Self.maxStrangerKeys,
                      let stranger = knownKeys.keys.first(where: { $0 != keys.peerID && !contacts.contains($0) }) {
                knownKeys.removeValue(forKey: stranger)
            }
        }
    }

    private func contactIDsLocked() -> Set<String> {
        Set(state.trustedPeers.map(\.peerID) + state.pendingRequests.map(\.peerID))
            .union(state.unsentNotices?.keys.map { $0 } ?? [])
    }
    #endif

    // MARK: - Approvals and Revocations That Wait for a Relay

    /// The peers that still have to be told of an approval (`trust_accepted`) or a revocation
    /// (`trust_revoked`). Saved, so that it also happens after a restart.
    var unsentNotices: [String: TrustInboxKind] {
        lock.withLock { (state.unsentNotices ?? [:]).compactMapValues(TrustInboxKind.init(rawValue:)) }
    }

    /// Notes in the same write as a decision that the peer has to be told of it, so that it is not forgotten
    /// if the program ends before it is sent.
    private func noteLocked(_ kind: TrustInboxKind, for key: String) {
        state.unsentNotices = (state.unsentNotices ?? [:]).merging([key: kind.rawValue]) { $1 }
    }

    /// Notes what to tell `peerID`. A later decision replaces an earlier one that was not sent.
    /// - Returns: false if `kind` no longer holds, because the user has decided otherwise meanwhile.
    @discardableResult
    func addUnsentNotice(_ kind: TrustInboxKind, peerID: String) -> Bool {
        let key = peerID.lowercased()
        return change {
            guard state.trustedPeers.contains(where: { $0.peerID == key }) == (kind == .trustAccepted) else { return false }
            noteLocked(kind, for: key)
            persistLocked()
            return true
        }
    }

    /// Forgets a notice that was sent, unless another decision replaced it meanwhile.
    func removeUnsentNotice(_ kind: TrustInboxKind, peerID: String) {
        let key = peerID.lowercased()
        change {
            guard state.unsentNotices?[key] == kind.rawValue else { return }
            state.unsentNotices?[key] = nil
            persistLocked()
        }
    }

    // MARK: - Trust Request Lifecycle

    /// Records that a relay has taken an outgoing request.
    /// - Parameter attempt: The one that was sent (``PendingTrustRequest/attempt``). Another request may have
    ///   replaced it meanwhile, which then still has to be sent. Nil for the current one.
    func markRequestSent(peerID: String, attempt: String? = nil) {
        let key = peerID.lowercased()
        change {
            guard let index = state.pendingRequests.firstIndex(where: { $0.peerID == key && $0.direction == .outgoing }),
                  attempt == nil || state.pendingRequests[index].attempt == attempt else { return }
            state.pendingRequests[index].sentAt = Date()
            persistLocked()
        }
    }

    public func recordOutgoingRequest(
        peerID: String,
        displayName: String,
        zoneName: String = "",
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted,
        inviteToken: String? = nil,
        viaDirectory: Bool = false,
        isForVisit: Bool = false
    ) -> PendingTrustRequest {
        let key = peerID.lowercased()
        return change {
            state.pendingRequests.removeAll { $0.peerID == key && $0.direction == .outgoing }
            var req = PendingTrustRequest(
                direction: .outgoing,
                peerID: key,
                displayName: displayName,
                zoneName: zoneName,
                note: note,
                requestedAt: Date(),
                draftPermissions: permissions,
                inviteToken: inviteToken,
                viaDirectory: viaDirectory
            )
            if isForVisit { req.isForVisit = true }
            state.pendingRequests.insert(req, at: 0)
            persistLocked()
            return req
        }
    }

    /// Whether the user asked for trust in this peer, and the peer has not answered yet.
    func hasOutgoingRequest(to peerID: String) -> Bool {
        let key = peerID.lowercased()
        return lock.withLock { state.pendingRequests.contains { $0.peerID == key && $0.asksForTrust } }
    }

    public func cancelOutgoingRequest(peerID: String) {
        let key = peerID.lowercased()
        change {
            state.pendingRequests.removeAll { $0.peerID == key && $0.direction == .outgoing }
            persistLocked()
        }
    }

    /// At most `count` characters and `4 * count` bytes of `text`: one character can be made of any
    /// number of combining marks.
    static func limited(_ text: String, to count: Int) -> String {
        var result = ""
        for character in text.prefix(count) {
            guard result.utf8.count + character.utf8.count <= 4 * count else { break }
            result.append(character)
        }
        return result
    }

    /// Process an incoming signed Trust Request, enforcing blocklist, 24h ignore cooldown,
    /// privacy policy, and one-time invite auto-approval.
    ///
    /// - Parameter viaDirectory: the sender says it found this node in the public Directory;
    ///   such requests are ignored under `.codesAndInvitesOnly`. The sender chooses it, so it is not
    ///   what keeps strangers out: under that policy the node publishes no Directory card.
    /// - Parameter answerToken: See ``PendingTrustRequest/answerToken``.
    public func recordIncomingRequest(
        peerID: String,
        displayName: String,
        zoneName: String,
        note: String,
        inviteToken: String?,
        privacyPolicy: RequestPrivacyPolicy,
        viaDirectory: Bool = false,
        answerToken: String? = nil,
        now: Date = Date()
    ) -> IncomingRequestDisposition {
        let key = peerID.lowercased()
        // Anyone can send a request and each one rewrites the whole file, so the sender does not get
        // to choose its size. The limits are those of `IncomingTrustMessage` for our own requests.
        let displayName = Self.limited(displayName, to: 48)
        let zoneName = Self.limited(zoneName, to: 32)
        let note = Self.limited(note, to: 140)
        let answerToken = answerToken.flatMap { $0.utf8.count <= 128 ? $0 : nil }
        return change {
            if state.blockedPeers.contains(where: { $0.peerID == key }) {
                return .ignored(reason: "Peer is blocked.")
            }
            if let index = state.trustedPeers.firstIndex(where: { $0.peerID == key }) {
                let usedUp = useUpLocked(inviteToken)
                if let answerToken { state.trustedPeers[index].answerToken = answerToken }
                if usedUp || answerToken != nil { persistLocked() }
                return .alreadyTrusted(state.trustedPeers[index])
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
                    displayName: displayName.isEmpty ? NodeIdentity.fingerprint(forPeerID: key) : displayName,
                    zoneName: zoneName,
                    note: note,
                    permissions: consumed.presetPermissions,
                    shareOverrides: consumed.presetShareOverrides,
                    approvedAt: now,
                    lastSeenAt: now
                )
                state.trustedPeers.insert(peer, at: 0)
                noteLocked(.trustAccepted, for: key)
                persistLocked()
                return .autoApprovedByInvite(peer)
            }

            // Mutual request shortcut: if we already sent an outgoing request to this peer, auto-approve!
            if let outIdx = state.pendingRequests.firstIndex(where: { $0.peerID == key && $0.asksForTrust }) {
                let outgoing = state.pendingRequests.remove(at: outIdx)
                let peer = TrustedPeerRecord(
                    peerID: key,
                    displayName: displayName.isEmpty ? outgoing.displayName : displayName,
                    zoneName: zoneName.isEmpty ? outgoing.zoneName : zoneName,
                    note: note,
                    permissions: outgoing.draftPermissions,
                    approvedAt: now,
                    lastSeenAt: now,
                    answerToken: answerToken
                )
                state.trustedPeers.insert(peer, at: 0)
                noteLocked(.trustAccepted, for: key)
                persistLocked()
                return .autoApprovedByInvite(peer)
            }

            if privacyPolicy == .paused {
                return .ignored(reason: "Incoming requests are paused.")
            }
            // `viaDirectory` is the sender's own advisory flag: a by-peer-code request and a
            // directory-discovered request both address the same inbox topic derived from this
            // node's public peer ID, so the recipient cannot cryptographically tell them apart. A
            // sender could therefore clear the flag to slip past this filter. That is not a trust
            // bypass: crossing this point only queues a pending request; nothing is auto-approved
            // and the user still approves every incoming request by hand. An invite, by contrast,
            // is verified above because it carries a token this node issued.
            if privacyPolicy == .codesAndInvitesOnly && viaDirectory {
                return .ignored(reason: "Only requests by peer code or invite link are accepted.")
            }

            // Deduplicate: at most 1 pending incoming request per pubkey
            if let existingIdx = state.pendingRequests.firstIndex(where: { $0.peerID == key && $0.direction == .incoming }) {
                var updated = state.pendingRequests[existingIdx]
                updated.displayName = displayName.isEmpty ? updated.displayName : displayName
                updated.zoneName = zoneName.isEmpty ? updated.zoneName : zoneName
                updated.note = note.isEmpty ? updated.note : note
                updated.answerToken = answerToken ?? updated.answerToken
                state.pendingRequests[existingIdx] = updated
                persistLocked()
                return .queued(updated)
            }

            let req = PendingTrustRequest(
                direction: .incoming,
                peerID: key,
                displayName: displayName.isEmpty ? NodeIdentity.fingerprint(forPeerID: key) : displayName,
                zoneName: zoneName,
                note: note,
                requestedAt: now,
                draftPermissions: .defaultTrusted,
                inviteToken: inviteToken.flatMap { $0.utf8.count <= 128 ? $0 : nil },
                answerToken: answerToken
            )
            if state.pendingRequests.count(where: { $0.direction == .incoming }) >= Self.maxPendingIncomingRequests,
               let index = mostCrowdedIncomingLocked() {
                state.pendingRequests.remove(at: index)
            }
            state.pendingRequests.insert(req, at: 0)
            persistLocked()
            return .queued(req)
        }
    }

    /// The incoming request that followed the one before it most closely. New identities cost nothing, so
    /// one sender can fill the list. Its requests arrive together, and dropping one of those instead of the
    /// oldest keeps the requests of others.
    private func mostCrowdedIncomingLocked() -> Int? {
        // Newest first.
        let incoming = state.pendingRequests.indices.filter { state.pendingRequests[$0].direction == .incoming }
        return zip(incoming, incoming.dropFirst()).min { first, second in
            func gap(_ pair: (Int, Int)) -> TimeInterval {
                state.pendingRequests[pair.0].requestedAt.timeIntervalSince(state.pendingRequests[pair.1].requestedAt)
            }
            return gap(first) < gap(second)
        }?.0
    }

    @discardableResult
    public func approveIncoming(
        peerID: String,
        permissions: PeerPermissions? = nil,
        shareOverrides: [String: AFPShareAccessLevel] = [:]
    ) -> TrustedPeerRecord? {
        let key = peerID.lowercased()
        return change {
            guard let idx = state.pendingRequests.firstIndex(where: { $0.peerID == key && $0.direction == .incoming }) else {
                return state.trustedPeers.first { $0.peerID == key }
            }
            let req = state.pendingRequests.remove(at: idx)
            state.pendingRequests.removeAll { $0.peerID == key }
            state.blockedPeers.removeAll { $0.peerID == key }
            state.ignoredCooldownUntil.removeValue(forKey: key)
            noteLocked(.trustAccepted, for: key)
            if let trusted = state.trustedPeers.firstIndex(where: { $0.peerID == key }) {
                if let permissions { state.trustedPeers[trusted].permissions = permissions }
                state.trustedPeers[trusted].shareOverrides.merge(shareOverrides) { _, new in new }
                persistLocked()
                return state.trustedPeers[trusted]
            }
            let record = TrustedPeerRecord(
                peerID: key,
                displayName: req.displayName,
                zoneName: req.zoneName,
                note: req.note,
                permissions: permissions ?? req.draftPermissions,
                shareOverrides: shareOverrides,
                approvedAt: Date(),
                lastSeenAt: Date(),
                answerToken: req.answerToken
            )
            state.trustedPeers.insert(record, at: 0)
            persistLocked()
            return record
        }
    }

    /// Called when a peer we sent an outgoing request to sends back `trust_accepted`.
    /// - Parameter inviteToken: The one in the answer, if it is to a request in the Lobby.
    /// - Returns: The peer, or nil if there was no such request and the peer is not trusted.
    @discardableResult
    public func markOutgoingAccepted(
        peerID: String,
        displayName: String,
        zoneName: String,
        inviteToken: String? = nil
    ) -> TrustedPeerRecord? {
        let key = peerID.lowercased()
        return change {
            if let existing = state.trustedPeers.first(where: { $0.peerID == key }) {
                // Both sides may have approved. A request of ours that is still open is answered as well.
                let usedUp = useUpLocked(inviteToken)
                if usedUp || state.pendingRequests.contains(where: { $0.peerID == key }) {
                    state.pendingRequests.removeAll { $0.peerID == key }
                    persistLocked()
                }
                return existing
            }
            guard let idx = state.pendingRequests.firstIndex(where: { $0.peerID == key && $0.asksForTrust }) else {
                return nil
            }
            let req = state.pendingRequests.remove(at: idx)
            state.unsentNotices?[key] = nil
            _ = useUpLocked(inviteToken)
            // The peer may have asked as well. Its request is settled now.
            state.pendingRequests.removeAll { $0.peerID == key }
            let record = TrustedPeerRecord(
                peerID: key,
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
        change {
            state.pendingRequests.removeAll { $0.peerID == key && $0.direction == .incoming }
            state.ignoredCooldownUntil[key] = Date().addingTimeInterval(cooldown)
            persistLocked()
        }
    }

    public func removeTrustedPeer(peerID: String) {
        let key = peerID.lowercased()
        change {
            if state.trustedPeers.contains(where: { $0.peerID == key }) { noteLocked(.trustRevoked, for: key) }
            state.trustedPeers.removeAll { $0.peerID == key }
            withdrawLobbyInvitesLocked()
            persistLocked()
        }
    }

    public func blockPeer(peerID: String, displayName: String = "") {
        let key = peerID.lowercased()
        change {
            let knownName = displayName.isEmpty
                ? (state.trustedPeers.first(where: { $0.peerID == key })?.displayName
                   ?? state.pendingRequests.first(where: { $0.peerID == key })?.displayName
                   ?? "")
                : displayName
            if state.trustedPeers.contains(where: { $0.peerID == key }) { noteLocked(.trustRevoked, for: key) }
            state.trustedPeers.removeAll { $0.peerID == key }
            state.pendingRequests.removeAll { $0.peerID == key }
            withdrawLobbyInvitesLocked()
            if !state.blockedPeers.contains(where: { $0.peerID == key }) {
                state.blockedPeers.insert(BlockedPeerRecord(peerID: key, displayName: knownName), at: 0)
            }
            persistLocked()
        }
    }

    public func unblockPeer(peerID: String) {
        let key = peerID.lowercased()
        change {
            state.blockedPeers.removeAll { $0.peerID == key }
            state.ignoredCooldownUntil.removeValue(forKey: key)
            persistLocked()
        }
    }

    public func updatePermissions(peerID: String, _ mutate: (inout PeerPermissions) -> Void) {
        let key = peerID.lowercased()
        change {
            guard let idx = state.trustedPeers.firstIndex(where: { $0.peerID == key }) else { return }
            mutate(&state.trustedPeers[idx].permissions)
            persistLocked()
        }
    }

    public func setShareOverride(peerID: String, shareName: String, level: AFPShareAccessLevel?) {
        let key = peerID.lowercased()
        change {
            guard let idx = state.trustedPeers.firstIndex(where: { $0.peerID == key }) else { return }
            if let level {
                state.trustedPeers[idx].shareOverrides[shareName] = level
            } else {
                state.trustedPeers[idx].shareOverrides.removeValue(forKey: shareName)
            }
            persistLocked()
        }
    }

    /// Gives a share that is being renamed the per-peer levels it has under its old name, also in
    /// unused invites. Levels left over from an earlier share of the new name are dropped. Call
    /// ``removeShareOverrides(shareName:)`` for the old name once nothing uses it any more.
    public func copyShareOverrides(from oldName: String, to newName: String) {
        guard oldName != newName else { return }
        change {
            guard hasShareOverridesLocked(oldName) || hasShareOverridesLocked(newName) else { return }
            for idx in state.trustedPeers.indices {
                state.trustedPeers[idx].shareOverrides[newName] = state.trustedPeers[idx].shareOverrides[oldName]
            }
            for idx in state.inviteTokens.indices {
                state.inviteTokens[idx].presetShareOverrides[newName] = state.inviteTokens[idx].presetShareOverrides[oldName]
            }
            persistLocked()
        }
    }

    /// Forgets the levels of a share that is gone, so that the next share of that name does not get them.
    public func removeShareOverrides(shareName: String) {
        change {
            guard hasShareOverridesLocked(shareName) else { return }
            for idx in state.trustedPeers.indices { state.trustedPeers[idx].shareOverrides[shareName] = nil }
            for idx in state.inviteTokens.indices { state.inviteTokens[idx].presetShareOverrides[shareName] = nil }
            persistLocked()
        }
    }

    private func hasShareOverridesLocked(_ shareName: String) -> Bool {
        state.trustedPeers.contains { $0.shareOverrides[shareName] != nil }
            || state.inviteTokens.contains { $0.presetShareOverrides[shareName] != nil }
    }

    public func touchLastSeen(peerID: String, displayName: String? = nil, zoneName: String? = nil) {
        let key = peerID.lowercased()
        change {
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

    // MARK: - Changes by Other Processes

    /// Runs `body`, which changes `state` and saves it.
    ///
    /// The app, the daemon, `aft p2p run` and each `aft p2p` command have a store of their own on the
    /// same file. So the file stays locked during a change, and what others wrote is read first:
    /// saving an older copy would undo it, for example a block.
    private func change<T>(_ body: () -> T) -> T {
        lock.withLock {
            #if !os(WASI)
            if let url = storageURL {
                do {
                    return try InterProcessFileLock.withExclusiveLock(for: url) {
                        reloadIfReplacedLocked()
                        return body()
                    }
                } catch {
                    trustLogger.warning("\(error.localizedDescription)")
                }
            }
            #endif
            return body()
        }
    }

    #if !os(WASI)
    /// What other processes changed, for a running node to act on.
    struct OutsideChanges {
        /// Peers whose trust, permissions or share access changed, with their record from before, or
        /// nil if they were not trusted.
        var peersBefore: [String: TrustedPeerRecord?] = [:]
        /// New requests in either direction.
        var newRequests: [PendingTrustRequest] = []
        var hasNewBlocks = false
    }

    private struct FileStamp: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            self.inode = inode.uint64Value
            self.size = size.uint64Value
            self.modified = modified
        }
    }

    /// Reads the file again if another process replaced it.
    func reloadIfReplaced() {
        lock.withLock { reloadIfReplacedLocked() }
    }

    /// Reads the file again if needed, and returns what other processes changed since the last call.
    func takeOutsideChanges() -> OutsideChanges {
        lock.withLock {
            reloadIfReplacedLocked()
            defer { outsideChanges = OutsideChanges() }
            return outsideChanges
        }
    }

    private func reloadIfReplacedLocked() {
        guard let url = storageURL, let file = FileStamp(url), file != knownFile else { return }
        let old = state
        load()

        let before = Dictionary(old.trustedPeers.map { ($0.peerID, $0) }) { first, _ in first }
        let after = Dictionary(state.trustedPeers.map { ($0.peerID, $0) }) { first, _ in first }
        for key in Set(before.keys).union(after.keys) where outsideChanges.peersBefore[key] == nil {
            guard before[key]?.permissions != after[key]?.permissions
                    || before[key]?.shareOverrides != after[key]?.shareOverrides else { continue }
            outsideChanges.peersBefore[key] = .some(before[key])
        }
        let oldRequests = Set(old.pendingRequests.map(\.id))
        outsideChanges.newRequests += state.pendingRequests.filter { !oldRequests.contains($0.id) }
        let oldBlocks = Set(old.blockedPeers.map(\.peerID))
        if state.blockedPeers.contains(where: { !oldBlocks.contains($0.peerID) }) {
            outsideChanges.hasNewBlocks = true
        }
    }
    #endif

    // MARK: - Persistence

    private struct OtherVersion: LocalizedError {
        var errorDescription: String? { "it is from another version of AfterTalk" }
    }

    private func load() {
        guard let url = storageURL, FileManager.default.fileExists(atPath: url.path) else { return }
        #if !os(WASI)
        // Taken first: if the file is replaced while it is read, it is read again.
        knownFile = FileStamp(url)
        #endif
        do {
            let loaded = try JSONDecoder().decode(PersistedState.self, from: Data(contentsOf: url))
            guard loaded.version == PersistedState.currentVersion else { throw OtherVersion() }
            state = loaded
            loadError = nil
            #if !os(WASI)
            for (peerID, bundle) in state.peerKeys where knownKeys[peerID] == nil {
                if let keys = NodePublicKeys(bundle: bundle), keys.peerID == peerID { knownKeys[peerID] = keys }
            }
            #endif
        } catch {
            // Keep the damaged file: the next save would otherwise destroy the blocklist and
            // the trusted peers for good.
            let kept = url.appendingPathExtension("unreadable")
            try? FileManager.default.removeItem(at: kept)
            try? FileManager.default.moveItem(at: url, to: kept)
            loadError = "Could not read '\(url.path)' (\(error.localizedDescription)); it was kept as '\(kept.lastPathComponent)'."
            trustLogger.error("\(loadError ?? "")")
        }
    }

    private func persistLocked() {
        guard let url = storageURL else { return }
        #if !os(WASI)
        let contacts = contactIDsLocked()
        state.peerKeys = knownKeys.filter { contacts.contains($0.key) }.mapValues(\.bundle)
        #endif
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // The file holds live invite tokens.
            try PrivateFile.write(encoder.encode(state), to: url)
            #if !os(WASI)
            knownFile = FileStamp(url)
            #endif
            saveError = nil
        } catch {
            saveError = "Could not save '\(url.path)': \(error.localizedDescription)"
            trustLogger.error("\(saveError ?? "")")
        }
    }
}
