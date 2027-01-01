// MCPApprovalStore.swift
// AfterTalkMCP
//
// Trust-once-approved client registry for AfterTalkGUI's in-process MCP host.
// New MCP clients connecting via `mcp.sock` or local HTTP enter Pending Approval;
// once approved by the user in MCP Activity, they are persisted (0600) and
// trusted automatically on future reconnects until explicitly revoked.

#if !os(WASI)
public import Foundation

/// Persisted record of an approved MCP client identity.
public struct ApprovedMCPClient: Codable, Equatable, Identifiable, Sendable {
    public let id: String               // Stable client identifier (normalized clientName)
    public var displayName: String      // Client display name (e.g. "Claude Desktop")
    public var version: String          // Last seen clientInfo.version
    public var approvedAt: Date
    public var lastSeenAt: Date
    public var readOnly: Bool

    public init(
        id: String,
        displayName: String,
        version: String = "",
        approvedAt: Date = Date(),
        lastSeenAt: Date = Date(),
        readOnly: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.version = version
        self.approvedAt = approvedAt
        self.lastSeenAt = lastSeenAt
        self.readOnly = readOnly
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
    private var pending: [UUID: (info: PendingMCPApproval, continuation: CheckedContinuation<Bool, Never>)] = [:]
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

    /// Checks if a client is already approved; if not, registers a pending request and
    /// suspends until the user approves, denies, or `timeout` elapses.
    public func authorizeClient(
        name: String,
        version: String,
        transportDescription: String,
        timeout: Duration = .seconds(60)
    ) async -> Bool {
        let clientID = Self.normalizeClientID(name)
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "MCP Client" : name

        if autoApproveAll {
            if var existing = approved[clientID] {
                existing.lastSeenAt = Date()
                existing.version = version
                approved[clientID] = existing
            } else {
                approved[clientID] = ApprovedMCPClient(
                    id: clientID,
                    displayName: displayName,
                    version: version
                )
            }
            persist()
            emitChange()
            return true
        }

        if var existing = approved[clientID] {
            existing.lastSeenAt = Date()
            existing.version = version
            approved[clientID] = existing
            persist()
            emitChange()
            return true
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
            pending[requestID] = (info, continuation)
            emitChange()
        }
        timeoutTask.cancel()
        return decision
    }

    /// Approves a pending client request, persisting trust for future reconnects.
    public func approve(requestID: UUID, readOnly: Bool = false) {
        resolvePending(id: requestID, approved: true, readOnly: readOnly)
    }

    /// Denies a pending client request and rejects its connection.
    public func deny(requestID: UUID) {
        resolvePending(id: requestID, approved: false)
    }

    /// Pre-approves a client ID directly (used by tests or CLI provisioning).
    public func preApprove(name: String, version: String = "", readOnly: Bool = false) {
        let clientID = Self.normalizeClientID(name)
        approved[clientID] = ApprovedMCPClient(
            id: clientID,
            displayName: name,
            version: version,
            readOnly: readOnly
        )
        persist()
        emitChange()
    }

    /// Revokes an approved client and immediately disconnects all its active sessions.
    public func revoke(clientID: String) {
        approved.removeValue(forKey: clientID)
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
    public func isClientReadOnly(_ name: String) -> Bool {
        approved[Self.normalizeClientID(name)]?.readOnly ?? !autoApproveAll
    }

    /// Returns the persisted `displayName` for an approved client matching `name`, if any.
    public func displayName(for name: String) -> String? {
        approved[Self.normalizeClientID(name)]?.displayName
    }

    /// Registers an active connected session with its teardown callback.
    public func registerConnection(
        id: UUID = UUID(),
        clientName: String,
        version: String,
        transportDescription: String,
        disconnect: @escaping @Sendable () -> Void
    ) -> UUID {
        let info = ConnectedMCPClientInfo(
            id: id,
            clientID: Self.normalizeClientID(clientName),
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
            approved[entry.info.clientID] = ApprovedMCPClient(
                id: entry.info.clientID,
                displayName: entry.info.displayName,
                version: entry.info.version,
                readOnly: readOnly
            )
            persist()
        }
        entry.continuation.resume(returning: isApproved)
        if isApproved {
            // A client can send a second request before the first is answered. Trust is given to the client,
            // so the alert for the second would ask the same thing again.
            for (otherID, other) in pending where other.info.clientID == entry.info.clientID {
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
