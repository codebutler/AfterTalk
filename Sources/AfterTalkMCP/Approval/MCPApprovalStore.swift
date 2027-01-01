// MCPApprovalStore.swift
// AfterTalkMCP
//
// Trust-once-approved client registry for AfterTalkGUI's in-process MCP host.
// New MCP clients connecting via `mcp.sock` enter Pending Approval; once approved by
// the user in Settings > MCP, they are persisted (0600) and trusted automatically on
// future reconnects until explicitly revoked. An approval belongs to the program that
// connected (`MCPLocalPeer.approvalKey`), never to the name a client reports.

#if !os(WASI)
public import Foundation

/// Persisted record of an approved MCP client identity.
public struct ApprovedMCPClient: Codable, Equatable, Identifiable, Sendable {
    public let id: String               // Random per approval; the normalized name for records saved before `approvalKey`
    public var displayName: String      // Client display name (e.g. "Claude Desktop")
    public var version: String          // Last seen clientInfo.version
    public var approvedAt: Date
    public var lastSeenAt: Date
    public var readOnly: Bool
    /// The ``MCPLocalPeer/approvalKey`` of the program that was approved. Records saved before it existed have none:
    /// they are kept with their settings for reference, and admit no client.
    public var approvalKey: String?
    /// The program that started the client, shown in Settings.
    public var program: String?

    public init(
        id: String,
        displayName: String,
        version: String = "",
        approvedAt: Date = Date(),
        lastSeenAt: Date = Date(),
        readOnly: Bool = false,
        approvalKey: String? = nil,
        program: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.version = version
        self.approvedAt = approvedAt
        self.lastSeenAt = lastSeenAt
        self.readOnly = readOnly
        self.approvalKey = approvalKey
        self.program = program
    }

    /// Saved before approvals belonged to a program: the client has to be approved again.
    public var needsApprovalAgain: Bool { approvalKey == nil }

    /// Given to one connection only, because its program does not identify an assistant. Never saved.
    public var isSingleConnection: Bool {
        approvalKey?.hasPrefix(MCPApprovalStore.singleConnectionKeyPrefix) ?? false
    }
}

/// Pending first-time MCP client approval request shown in `MCPActivityScreen`.
public struct PendingMCPApproval: Equatable, Identifiable, Sendable {
    public let id: UUID
    /// The ``MCPLocalPeer/approvalKey`` of the program asking.
    public let clientID: String
    public let displayName: String
    public let version: String
    public let transportDescription: String
    public let requestedAt: Date
    /// The program that started the client.
    public let program: String

    public init(
        id: UUID = UUID(),
        clientID: String,
        displayName: String,
        version: String,
        transportDescription: String,
        requestedAt: Date = Date(),
        program: String = ""
    ) {
        self.id = id
        self.clientID = clientID
        self.displayName = displayName
        self.version = version
        self.transportDescription = transportDescription
        self.requestedAt = requestedAt
        self.program = program
    }

    /// The approval would last for this connection only.
    public var isSingleConnection: Bool { clientID.hasPrefix(MCPApprovalStore.singleConnectionKeyPrefix) }
}

/// Live connected MCP client session metadata.
public struct ConnectedMCPClientInfo: Equatable, Identifiable, Sendable {
    public let id: UUID
    /// The ``ApprovedMCPClient/id`` of the approval it connected with.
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
    /// Starts the ``MCPLocalPeer/approvalKey`` of a peer whose approval lasts for one connection.
    public static let singleConnectionKeyPrefix = "connection:"

    private let storageURL: URL?
    private var approved: [String: ApprovedMCPClient] = [:]
    private var pending: [UUID: (info: PendingMCPApproval, continuation: CheckedContinuation<String?, Never>)] = [:]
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

    /// Returns the approval of the program with `approvalKey`. Without one, registers a pending request and
    /// suspends until the user approves, denies, or `timeout` elapses.
    ///
    /// `name` is only shown to the user: it never selects an approval, so two clients that report the same name are
    /// approved, limited and revoked separately.
    ///
    /// - Parameter approvalKey: ``MCPLocalPeer/approvalKey`` of the connected program. Without it the client is refused.
    /// - Returns: The ``ApprovedMCPClient/id`` of the approval, or `nil` when the client is refused.
    public func authorizeClient(
        name: String,
        version: String,
        transportDescription: String,
        approvalKey: String?,
        program: String = "",
        timeout: Duration = .seconds(60)
    ) async -> String? {
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "MCP Client" : name

        if autoApproveAll {
            let key = approvalKey ?? "unidentified"
            let id = record(forKey: key)?.id ?? addRecord(key: key, displayName: displayName, version: version, program: program)
            touch(id, version: version)
            return id
        }
        guard let approvalKey else { return nil }

        if let existing = record(forKey: approvalKey) {
            touch(existing.id, version: version)
            return existing.id
        }

        let requestID = UUID()
        let info = PendingMCPApproval(
            id: requestID,
            clientID: approvalKey,
            displayName: displayName,
            version: version,
            transportDescription: transportDescription,
            program: program
        )

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.resolvePending(id: requestID, approved: false)
        }

        let decision = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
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

    /// Approves the program with `approvalKey` directly (used by tests or CLI provisioning).
    @discardableResult
    public func preApprove(name: String, approvalKey: String, version: String = "", readOnly: Bool = false) -> String {
        let id = record(forKey: approvalKey)?.id
            ?? addRecord(key: approvalKey, displayName: name, version: version, program: "")
        approved[id]?.readOnly = readOnly
        persist()
        emitChange()
        return id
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

    /// Whether the approval `clientID` still admits its client.
    public func isApproved(clientID: String) -> Bool {
        approved[clientID].map { !$0.needsApprovalAgain } ?? false
    }

    /// Returns whether a client is constrained to read-only mode.
    ///
    /// A client without an approval record, such as one that was just revoked, may change nothing.
    public func isClientReadOnly(clientID: String) -> Bool {
        guard let record = approved[clientID], !record.needsApprovalAgain else { return true }
        return record.readOnly
    }

    /// The name the list of recent calls shows for the approval `clientID`. It names the program too when another
    /// approval has the same name.
    public func activityName(clientID: String) -> String? {
        guard let record = approved[clientID] else { return nil }
        let normalized = Self.normalizeClientID(record.displayName)
        let shared = approved.values.contains { $0.id != clientID && Self.normalizeClientID($0.displayName) == normalized }
        guard shared, let program = record.program, !program.isEmpty else { return record.displayName }
        return "\(record.displayName) (\(URL(fileURLWithPath: program).lastPathComponent))"
    }

    /// Registers an active connected session with its teardown callback.
    ///
    /// - Parameter clientID: The ``ApprovedMCPClient/id`` the session was admitted with; revoking it ends the session.
    public func registerConnection(
        id: UUID = UUID(),
        clientID: String,
        clientName: String,
        version: String,
        transportDescription: String,
        disconnect: @escaping @Sendable () -> Void
    ) -> UUID {
        let info = ConnectedMCPClientInfo(
            id: id,
            clientID: clientID,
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

    /// Unregisters a closed client session. An approval for that connection only ends with it.
    public func unregisterConnection(id: UUID) {
        if let closed = connected.removeValue(forKey: id),
           approved[closed.info.clientID]?.isSingleConnection == true,
           !connected.values.contains(where: { $0.info.clientID == closed.info.clientID }) {
            approved.removeValue(forKey: closed.info.clientID)
        }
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
        guard isApproved else {
            entry.continuation.resume(returning: nil)
            emitChange()
            return
        }
        let key = entry.info.clientID
        let approvalID = record(forKey: key)?.id ?? addRecord(
            key: key,
            displayName: entry.info.displayName,
            version: entry.info.version,
            program: entry.info.program
        )
        approved[approvalID]?.readOnly = readOnly
        persist()
        entry.continuation.resume(returning: approvalID)
        // A program can send a second request before the first is answered. Trust is given to the program,
        // so the alert for the second would ask the same thing again.
        for (otherID, other) in pending where other.info.clientID == key {
            pending.removeValue(forKey: otherID)
            other.continuation.resume(returning: approvalID)
        }
        emitChange()
    }

    /// The approval of the program with `key`. Records saved before approval keys never match.
    private func record(forKey key: String) -> ApprovedMCPClient? {
        approved.values.first { $0.approvalKey == key }
    }

    private func addRecord(key: String, displayName: String, version: String, program: String) -> String {
        let id = "mcp-\(UUID().uuidString.lowercased())"
        approved[id] = ApprovedMCPClient(
            id: id,
            displayName: displayName,
            version: version,
            approvalKey: key,
            program: program.isEmpty ? nil : program
        )
        persist()
        emitChange()
        return id
    }

    private func touch(_ id: String, version: String) {
        approved[id]?.lastSeenAt = Date()
        if !version.isEmpty { approved[id]?.version = version }
        persist()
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
        guard let data = try? encoder.encode(approved.values.filter { !$0.isSingleConnection }) else { return }
        try? data.write(to: storageURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
    }
}
#endif
