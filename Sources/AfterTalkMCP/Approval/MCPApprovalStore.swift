// MCPApprovalStore.swift
// AfterTalkMCP
//
// Trust-once-approved client registry for AfterTalkGUI's in-process MCP host.
// New MCP clients connecting via `mcp.sock` or local HTTP enter Pending Approval;
// once approved by the user in MCP Activity, they are persisted (0600). A client is
// recognized on a later connection only by the per-client token issued for its approval,
// never by the name it reports.

#if !os(WASI)
public import Foundation
import Crypto
import Utilities

/// Persisted record of an approved MCP client identity.
public struct ApprovedMCPClient: Codable, Equatable, Identifiable, Sendable {
    /// Unique ID of this approval. Names are for display only: two clients with the same name get separate records.
    /// Records written before per-client tokens are keyed by the normalized name and have no `tokenHash`.
    public let id: String
    public var displayName: String      // Client display name (e.g. "Claude Desktop")
    public var version: String          // Last seen clientInfo.version
    public var approvedAt: Date
    public var lastSeenAt: Date
    public var readOnly: Bool
    /// SHA-256 (hex) of the client token that identifies this client on later connections.
    public var tokenHash: String?

    public init(
        id: String,
        displayName: String,
        version: String = "",
        approvedAt: Date = Date(),
        lastSeenAt: Date = Date(),
        readOnly: Bool = false,
        tokenHash: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.version = version
        self.approvedAt = approvedAt
        self.lastSeenAt = lastSeenAt
        self.readOnly = readOnly
        self.tokenHash = tokenHash
    }

    /// A record from before per-client tokens, which only named its client. It grants nothing; it is kept
    /// so its settings stay visible until the user approves the client again or removes the record.
    public var needsReapproval: Bool { tokenHash == nil }

    /// A short, non-secret piece of the record ID that tells apart approvals with the same name.
    public var shortTag: String { "#" + id.replacingOccurrences(of: "mcp-", with: "").prefix(6) }
}

/// The approved client a connection or request was admitted as.
public struct MCPClientIdentity: Equatable, Sendable {
    public let clientID: String
    public let displayName: String

    public init(clientID: String, displayName: String) {
        self.clientID = clientID
        self.displayName = displayName
    }
}

/// Pending first-time MCP client approval request shown in `MCPActivityScreen`.
public struct PendingMCPApproval: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let clientID: String
    public let displayName: String
    public let version: String
    public let transportDescription: String
    public let requestedAt: Date

    public init(
        id: UUID = UUID(),
        clientID: String,
        displayName: String,
        version: String,
        transportDescription: String,
        requestedAt: Date = Date()
    ) {
        self.id = id
        self.clientID = clientID
        self.displayName = displayName
        self.version = version
        self.transportDescription = transportDescription
        self.requestedAt = requestedAt
    }
}

/// Live connected MCP client session metadata.
public struct ConnectedMCPClientInfo: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let clientID: String
    public let displayName: String
    public let version: String
    public let transportDescription: String
    public let connectedAt: Date

    public init(
        id: UUID,
        clientID: String,
        displayName: String,
        version: String,
        transportDescription: String,
        connectedAt: Date = Date()
    ) {
        self.id = id
        self.clientID = clientID
        self.displayName = displayName
        self.version = version
        self.transportDescription = transportDescription
        self.connectedAt = connectedAt
    }
}

/// Recent MCP tool/resource call entry displayed in `MCPActivityScreen`.
public struct MCPActivityEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let clientName: String
    public let operation: String
    public let detail: String
    public let succeeded: Bool

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        clientName: String,
        operation: String,
        detail: String,
        succeeded: Bool
    ) {
        self.id = id
        self.timestamp = timestamp
        self.clientName = clientName
        self.operation = operation
        self.detail = detail
        self.succeeded = succeeded
    }
}

/// Snapshot of ``MCPApprovalStore`` state for GUI tables and `aftertalk://gui/state`.
public struct MCPApprovalSnapshot: Equatable, Sendable {
    public let approvedClients: [ApprovedMCPClient]
    public let pendingApprovals: [PendingMCPApproval]
    public let connectedClients: [ConnectedMCPClientInfo]
    public let recentActivity: [MCPActivityEntry]
}

/// Actor managing trust-once-approved MCP clients, live sessions, pending approval
/// continuations, revocation callbacks, and recent tool activity history.
public actor MCPApprovalStore {
    public static let maxActivityEntries = 200

    private let storageURL: URL?
    private var approved: [String: ApprovedMCPClient] = [:]
    private var pending: [UUID: (info: PendingMCPApproval, sessionKey: UUID?, continuation: CheckedContinuation<Bool, Never>)] = [:]
    /// Client tokens minted during this run, kept in memory so the GUI can copy them. Only hashes persist.
    private var issuedTokens: [String: String] = [:]
    private var connected: [UUID: (info: ConnectedMCPClientInfo, disconnect: @Sendable () -> Void)] = [:]
    private var activity: [MCPActivityEntry] = []
    private var autoApproveAll: Bool
    private var onChange: (@Sendable (MCPApprovalSnapshot) -> Void)?

    public init(
        storageURL: URL? = MCPApprovalStore.defaultStorageURL(),
        autoApproveAll: Bool = false
    ) {
        self.storageURL = storageURL
        self.autoApproveAll = autoApproveAll
        if let storageURL {
            self.approved = Self.loadFromDisk(storageURL)
        }
    }

    public static func defaultStorageURL() -> URL {
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("AfterTalkGUI", isDirectory: true)
            .appendingPathComponent("mcp_approved_clients.json")
        #else
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aftertalk/mcp_approved_clients.json")
        #endif
    }

    public func setOnChange(_ handler: (@Sendable (MCPApprovalSnapshot) -> Void)?) {
        onChange = handler
        if let handler {
            handler(makeSnapshot())
        }
    }

    public func snapshot() -> MCPApprovalSnapshot {
        makeSnapshot()
    }

    /// Normalizes a client name into a stable approval key.
    public static func normalizeClientID(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? "unknown-mcp-client" : trimmed
    }

    /// A new unique approval ID.
    static func makeClientID() -> String { "mcp-" + UUID().uuidString.lowercased() }

    /// Admits a client by its client token; a connection without a valid token waits for the user to approve it.
    ///
    /// `name` is only what the client reports and is shown in the approval prompt. It never selects an
    /// existing approval, so a client cannot take over another client's approval by reporting its name.
    /// Requests that share `sessionKey` share one prompt.
    public func admitClient(
        name: String,
        version: String,
        transportDescription: String,
        clientToken: String? = nil,
        sessionKey: UUID? = nil,
        timeout: Duration = .seconds(60)
    ) async -> MCPClientIdentity? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedName.isEmpty ? "MCP Client" : trimmedName

        if let clientToken, let identity = identity(forClientToken: clientToken) {
            if var existing = approved[identity.clientID] {
                existing.lastSeenAt = Date()
                existing.version = version
                approved[identity.clientID] = existing
                persist()
                emitChange()
            }
            return identity
        }

        // Requests of one session waiting at once share one prompt, so they become the same client.
        let waitingInSession = sessionKey.flatMap { key in pending.values.first { $0.sessionKey == key }?.info.clientID }
        let clientID = waitingInSession ?? Self.makeClientID()
        if autoApproveAll {
            addApproval(id: clientID, displayName: displayName, version: version, readOnly: false)
            return MCPClientIdentity(clientID: clientID, displayName: displayName)
        }

        let requestID = UUID()
        let info = PendingMCPApproval(
            id: requestID,
            clientID: clientID,
            displayName: displayName,
            version: version,
            transportDescription: transportDescription
        )

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.resolvePending(id: requestID, approved: false)
        }

        let decision = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            pending[requestID] = (info, sessionKey, continuation)
            emitChange()
        }
        timeoutTask.cancel()
        guard decision, let record = approved[clientID] else { return nil }
        return MCPClientIdentity(clientID: clientID, displayName: record.displayName)
    }

    /// Like ``admitClient(name:version:transportDescription:clientToken:sessionKey:timeout:)``, returning whether it admitted.
    public func authorizeClient(
        name: String,
        version: String,
        transportDescription: String,
        clientToken: String? = nil,
        timeout: Duration = .seconds(60)
    ) async -> Bool {
        await admitClient(
            name: name,
            version: version,
            transportDescription: transportDescription,
            clientToken: clientToken,
            timeout: timeout
        ) != nil
    }

    /// The approved client a client token belongs to, if any.
    public func identity(forClientToken token: String) -> MCPClientIdentity? {
        guard !token.isEmpty else { return nil }
        let hash = Self.hashClientToken(token)
        guard let record = approved.values.first(where: { record in
            record.tokenHash.map { constantTimeEqual($0.utf8, hash.utf8) } ?? false
        }) else { return nil }
        return MCPClientIdentity(clientID: record.id, displayName: record.displayName)
    }

    /// Whether `token` is the client token of an approved client.
    public func isClientToken(_ token: String) -> Bool {
        identity(forClientToken: token) != nil
    }

    /// Whether `clientID` still has an approval record.
    public func isApproved(clientID: String) -> Bool {
        approved[clientID] != nil
    }

    /// The name to show for a client, with its `shortTag` when another approval has the same name.
    public func activityName(for identity: MCPClientIdentity) -> String {
        guard let record = approved[identity.clientID],
              approved.values.contains(where: { $0.id != record.id && $0.displayName == record.displayName })
        else { return identity.displayName }
        return "\(record.displayName) \(record.shortTag)"
    }

    /// Returns the client token for an approved client, minting one (and replacing any earlier token) when
    /// this run has not issued one yet. Only the token's hash is persisted.
    public func clientToken(for clientID: String) -> String? {
        guard let record = approved[clientID], !record.needsReapproval else { return nil }
        if let token = issuedTokens[clientID], let stored = approved[clientID]?.tokenHash,
           constantTimeEqual(stored.utf8, Self.hashClientToken(token).utf8) {
            return token
        }
        let token = Self.makeClientToken()
        return assignClientToken(token, to: clientID) ? token : nil
    }

    /// Creates a new random client token (256 bits from the system CSPRNG). It does nothing until
    /// ``assignClientToken(_:to:)`` binds it to an approved client.
    public nonisolated static func makeClientToken() -> String {
        var rng = SystemRandomNumberGenerator()
        return "aftmcp_" + (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &rng)) }.joined()
    }

    /// Makes `token` the approved client's only valid token, replacing any earlier one.
    /// Returns `false` when the client is no longer approved.
    @discardableResult
    public func assignClientToken(_ token: String, to clientID: String) -> Bool {
        guard var record = approved[clientID], !record.needsReapproval else { return false }
        record.tokenHash = Self.hashClientToken(token)
        approved[clientID] = record
        issuedTokens[clientID] = token
        persist()
        emitChange()
        return true
    }

    static func hashClientToken(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Approves a pending client request, persisting trust for future reconnects.
    public func approve(requestID: UUID, readOnly: Bool = false) {
        resolvePending(id: requestID, approved: true, readOnly: readOnly)
    }

    /// Denies a pending client request and rejects its connection.
    public func deny(requestID: UUID) {
        resolvePending(id: requestID, approved: false)
    }

    /// Pre-approves a client directly (used by tests or CLI provisioning) and returns its client token.
    @discardableResult
    public func preApprove(name: String, version: String = "", readOnly: Bool = false) -> String {
        addApproval(id: Self.makeClientID(), displayName: name, version: version, readOnly: readOnly)
    }

    /// Stores a new approval with a fresh client token, and returns the token.
    @discardableResult
    private func addApproval(id: String, displayName: String, version: String, readOnly: Bool) -> String {
        let token = Self.makeClientToken()
        approved[id] = ApprovedMCPClient(
            id: id,
            displayName: displayName,
            version: version,
            readOnly: readOnly,
            tokenHash: Self.hashClientToken(token)
        )
        issuedTokens[id] = token
        persist()
        emitChange()
        return token
    }

    /// Revokes an approved client and immediately disconnects all its active sessions.
    public func revoke(clientID: String) {
        approved.removeValue(forKey: clientID)
        issuedTokens.removeValue(forKey: clientID)
        let matching = connected.filter { $0.value.info.clientID == clientID }
        for (connID, entry) in matching {
            connected.removeValue(forKey: connID)
            entry.disconnect()
        }
        persist()
        emitChange()
    }

    /// Returns whether a client is constrained to read-only mode.
    ///
    /// A client without an approval record, such as one that was just revoked, may change nothing.
    public func isClientReadOnly(_ clientID: String) -> Bool {
        guard let record = approved[clientID], !record.needsReapproval else { return !autoApproveAll }
        return record.readOnly
    }

    /// Registers an active connected session with its teardown callback.
    public func registerConnection(
        id: UUID = UUID(),
        clientID: String? = nil,
        clientName: String,
        version: String,
        transportDescription: String,
        disconnect: @escaping @Sendable () -> Void
    ) -> UUID {
        let info = ConnectedMCPClientInfo(
            id: id,
            clientID: clientID ?? Self.normalizeClientID(clientName),
            displayName: clientName,
            version: version,
            transportDescription: transportDescription
        )
        connected[id] = (info, disconnect)
        if var rec = approved[info.clientID] {
            rec.lastSeenAt = Date()
            approved[info.clientID] = rec
        }
        emitChange()
        return id
    }

    /// Unregisters a closed client session.
    public func unregisterConnection(id: UUID) {
        connected.removeValue(forKey: id)
        emitChange()
    }

    /// Disconnects all active sessions (called on shutdown or when MCP Server is toggled off).
    public func disconnectAll() {
        let all = Array(connected.values)
        connected.removeAll()
        for entry in all {
            entry.disconnect()
        }
        let allPending = Array(pending.keys)
        for pid in allPending {
            resolvePending(id: pid, approved: false)
        }
        emitChange()
    }

    /// Appends an entry to the bounded recent-activity log shown in `MCPActivityScreen`.
    public func recordActivity(
        clientName: String,
        operation: String,
        detail: String,
        succeeded: Bool
    ) {
        activity.insert(
            MCPActivityEntry(
                clientName: clientName,
                operation: operation,
                detail: detail,
                succeeded: succeeded
            ),
            at: 0
        )
        if activity.count > Self.maxActivityEntries {
            activity.removeLast(activity.count - Self.maxActivityEntries)
        }
        emitChange()
    }

    /// Clears recent activity history.
    public func clearActivity() {
        activity.removeAll(keepingCapacity: true)
        emitChange()
    }

    // MARK: - Private Helpers

    private func resolvePending(id: UUID, approved isApproved: Bool, readOnly: Bool = false) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        if isApproved {
            addApproval(
                id: entry.info.clientID,
                displayName: entry.info.displayName,
                version: entry.info.version,
                readOnly: readOnly
            )
        }
        entry.continuation.resume(returning: isApproved)
        if isApproved, let sessionKey = entry.sessionKey {
            // One session can send a second request before the first is answered; the alert for the second
            // would ask the same thing again.
            for (otherID, other) in pending where other.sessionKey == sessionKey {
                pending.removeValue(forKey: otherID)
                other.continuation.resume(returning: true)
            }
        }
        emitChange()
    }

    private func makeSnapshot() -> MCPApprovalSnapshot {
        MCPApprovalSnapshot(
            approvedClients: approved.values.sorted { $0.lastSeenAt > $1.lastSeenAt },
            pendingApprovals: pending.values.map(\.info).sorted { $0.requestedAt < $1.requestedAt },
            connectedClients: connected.values.map(\.info).sorted { $0.connectedAt < $1.connectedAt },
            recentActivity: activity
        )
    }

    private func emitChange() {
        if let onChange {
            onChange(makeSnapshot())
        }
    }

    private static func loadFromDisk(_ url: URL) -> [String: ApprovedMCPClient] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let list = try? decoder.decode([ApprovedMCPClient].self, from: data) else { return [:] }
        return Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func persist() {
        guard let storageURL else { return }
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(Array(approved.values)) else { return }
        try? data.write(to: storageURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
    }
}
#endif
