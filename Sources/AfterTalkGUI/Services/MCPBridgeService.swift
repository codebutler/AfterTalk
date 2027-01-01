// MCPBridgeService.swift
// AfterTalkGUI
//
// In-process Model Context Protocol (MCP) server bridge for AfterTalkGUI:
// - Hosts an owner-only (0600) Unix domain socket listener (`mcp.sock`) for
//   automatic attachment by `aft mcp`, plus an optional localhost Streamable HTTP
//   endpoint (`http://127.0.0.1:8748/mcp`).
// - Enforces trust-once-approved client admission via `MCPApprovalStore`, posting
//   native OS notifications and surfacing pending/approved clients + recent tool
//   activity to `MCPActivityScreen`.
// - Hosts `GUIMCPBackend` (see `GUIMCPBackend.swift` + extensions) wrapping
//   `StandaloneMCPBackend` (zero protocol duplication) while exposing live
//   `AfterTalkGUI` state, actions, screenshots, packet monitor, P2P, and services.

import Foundation
import MCP
import AFPServer
import AfterTalkClient
import AfterTalkMCP
import SwiftImGui

/// MainActor observable controller owning the live AfterTalkGUI MCP bridge.
@MainActor
final class MCPBridgeService {
    static let settings = StoredSettings<MCPBridgeService>(
        key: "AfterTalkGUI.MCPPreferences.v1",
        fields: [
            .value("enabled", \.isEnabled),
            .value("enableLocalHTTP", \.enableLocalHTTP),
            .value("httpPort", get: { $0.httpPort }, set: {
                $0.httpPort = $1.isEmpty ? "\(LocalMCPHTTPServer.defaultPort)" : $1
            }),
            .value("readOnly", \.readOnly),
        ]
    )

    // Persisted configuration
    @State var isEnabled: Bool = true
    @State var enableLocalHTTP: Bool = false
    @State var httpPort: String = "\(LocalMCPHTTPServer.defaultPort)"
    @State var readOnly: Bool = false

    // Live runtime state mirrored for Platinum UI
    @State var isListening: Bool = false
    @State var isHTTPListening: Bool = false
    @State var boundHTTPPort: Int = 0
    @State var socketPath: String = MCPConfiguration.defaultSocketPath()
    @State var statusMessage: String = "MCP Server is off."
    @State var errorMessage: String = ""

    @State var pendingApprovals: [PendingMCPApproval] = []
    @State var approvedClients: [ApprovedMCPClient] = []
    @State var recentActivity: [MCPActivityEntry] = []

    /// The client selected in the list, by ID: requests expire and clients are sorted by last use, so
    /// rows move by themselves.
    @State var selectedPendingID: PendingMCPApproval.ID?
    @State var selectedApprovedID: ApprovedMCPClient.ID?

    var selectedPending: PendingMCPApproval? { pendingApprovals.first { $0.id == selectedPendingID } }
    /// Client tokens issued from this window during this launch, by client ID.
    private var copiedClientTokens: [String: String] = [:]
    var selectedApproved: ApprovedMCPClient? { approvedClients.first { $0.id == selectedApprovedID } }
    @State var socketPathCopied: Bool = false
    @State var httpTokenCopied: Bool = false
    private(set) var startInvocationCount: Int = 0

    private let approvalStore: MCPApprovalStore
    private let runner = ServiceRunner()
    private var socketPathCopiedTask: Task<Void, Never>?
    private var httpTokenCopiedTask: Task<Void, Never>?
    private var httpToken = ""
    private var notifiedPendingIDs: Set<UUID> = []
    var isDemoSeeded = false
    private weak var boundAppState: AppState?

    init() {
        self.approvalStore = MCPApprovalStore()
        loadPersistedConfig()
    }

    // MARK: - Persistence

    func loadPersistedConfig() {
        Self.settings.load(into: self)
    }

    func persistConfig() {
        Self.settings.save(self)
    }

    // MARK: - HTTP Token

    /// Bearer token of the local HTTP endpoint, created and stored with the other passwords on first use.
    func currentHTTPToken() -> String {
        if httpToken.isEmpty {
            if isDemoSeeded {
                httpToken = String(repeating: "0123456789abcdef", count: 4)
            } else if let stored = GUIKeychain.loadServiceSecret(.mcpHTTP), !stored.isEmpty {
                httpToken = stored
            } else {
                createHTTPToken()
            }
        }
        return httpToken
    }

    /// Replaces the token. Clients that use the old one are refused from now on.
    func regenerateHTTPToken() {
        guard !isDemoSeeded else { return }
        createHTTPToken()
        if enableLocalHTTP { restartIfRunning() }
    }

    private func createHTTPToken() {
        httpToken = LocalMCPHTTPServer.makeBearerToken()
        GUIKeychain.saveServiceSecret(httpToken, for: .mcpHTTP)
    }

    func copyHTTPToken() {
        PlatformBridge.copyToClipboard(currentHTTPToken())
        httpTokenCopied = true
        httpTokenCopiedTask?.cancel()
        httpTokenCopiedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.httpTokenCopied = false
        }
    }

    // MARK: - Lifecycle

    func startIfEnabled(appState: AppState) {
        boundAppState = appState
        guard isEnabled else {
            statusMessage = "MCP Server is off."
            return
        }
        guard !isListening, !runner.isActive else { return }
        start(appState: appState)
    }

    func start(appState: AppState, persistStart: Bool = true) {
        startInvocationCount += 1
        boundAppState = appState
        if persistStart && !isEnabled {
            isEnabled = true
            persistConfig()
        }
        errorMessage = ""
        let path = MCPConfiguration.defaultSocketPath()
        socketPath = path
        let desiredHTTP = enableLocalHTTP
        let desiredPort = Int(httpPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? LocalMCPHTTPServer.defaultPort
        let ro = readOnly

        showStopped()
        runner.start { [self] run in
            await approvalStore.setOnChange { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.applyApprovalSnapshot(snapshot)
                }
            }

            var config = MCPConfiguration(
                serverName: "AfterTalk",
                serverVersion: "1.0.0",
                mode: .guiAttached,
                enabledProfiles: MCPProfile.defaultGUI,
                readOnly: ro,
                defaultInterface: appState.links.defaultInterface.isEmpty ? nil : appState.links.defaultInterface,
                useXPC: appState.shouldUseHelper(forInterface: appState.links.defaultInterface),
                socketPath: path
            )
            config.volumeStateDirectory = AFPVolumeStateStore.defaultDirectory
            let backend = GUIMCPBackend(appState: appState, configuration: config)
            run.onStop { await backend.shutdown() }
            let store = approvalStore

            let listener = UnixSocketListener(socketPath: path)
            run.onStop { await listener.stop() }
            try run.checkWanted()
            try await listener.start { transport, transportDesc in
                let (server, eventTask) = await MCPServerFactory.makeServer(
                    backend: backend,
                    approvalStore: store,
                    transportDescription: transportDesc,
                    sessionClientToken: { transport.bridgeClientToken }
                )
                do {
                    try await server.start(transport: transport)
                    try? await server.waitUntilFinished()
                } catch {
                    // Client disconnected or was rejected
                }
                eventTask.cancel()
                await server.stop()
            }
            try run.checkWanted()
            isListening = true

            if desiredHTTP {
                let http = LocalMCPHTTPServer(
                    bindHost: "127.0.0.1",
                    port: max(1, min(65535, desiredPort)),
                    bearerToken: currentHTTPToken(),
                    acceptsClientToken: { await store.isClientToken($0) },
                    makeServer: { transportDesc in
                        let (srv, _) = await MCPServerFactory.makeServer(
                            backend: backend,
                            approvalStore: store,
                            transportDescription: transportDesc
                        )
                        return srv
                    }
                )
                run.onStop { await http.stop() }
                do {
                    try await http.start()
                    let port = await http.boundPort
                    try run.checkWanted()
                    boundHTTPPort = port
                    isHTTPListening = true
                } catch {
                    try run.checkWanted()
                    errorMessage = "Unix socket active, but HTTP failed on port \(desiredPort): \(error.localizedDescription)"
                }
            }

            updateStatusLine()
            await refreshApprovalSnapshot()
            await run.untilStopped()
        } ended: { [self] error in
            showStopped()
            guard let error else { return }
            errorMessage = "Could not start MCP Unix socket: \(error.localizedDescription)"
            statusMessage = "MCP Server failed to start."
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop && isEnabled {
            isEnabled = false
            persistConfig()
        }
        showStopped()
        runner.stop()
    }

    private func showStopped() {
        isListening = false
        isHTTPListening = false
        boundHTTPPort = 0
        statusMessage = "MCP Server is off."
    }

    func restartIfRunning() {
        guard (isListening || runner.isActive), let appState = boundAppState else { return }
        start(appState: appState)
    }

    func updateStatusLine() {
        guard isListening else {
            statusMessage = "MCP Server is off."
            return
        }
        var parts = ["Unix socket ready"]
        if isHTTPListening && boundHTTPPort > 0 {
            parts.append("HTTP 127.0.0.1:\(boundHTTPPort)")
        }
        if readOnly {
            parts.append("Read-Only")
        }
        statusMessage = parts.joined(separator: ", ")
    }

    // MARK: - Approvals & Activity Actions

    func refreshApprovalSnapshot() async {
        guard !isDemoSeeded else { return }
        let snap = await approvalStore.snapshot()
        applyApprovalSnapshot(snap)
    }

    private func applyApprovalSnapshot(_ snap: MCPApprovalSnapshot) {
        guard !isDemoSeeded else { return }
        for item in snap.pendingApprovals where !notifiedPendingIDs.contains(item.id) {
            notifiedPendingIDs.insert(item.id)
            PlatformBridge.postNotification(
                title: "AfterTalk MCP Access Request",
                body: "\(item.displayName) wants to connect via \(item.transportDescription). Open Settings > MCP to approve."
            )
        }
        pendingApprovals = snap.pendingApprovals
        approvedClients = snap.approvedClients
        recentActivity = snap.recentActivity
    }

    func approveSelectedPending() {
        guard let item = selectedPending else { return }
        selectedPendingID = nil
        if isDemoSeeded {
            pendingApprovals.removeAll { $0.id == item.id }
            approvedClients.insert(
                ApprovedMCPClient(
                    id: item.clientID,
                    displayName: item.displayName,
                    version: item.version,
                    approvedAt: Date(),
                    lastSeenAt: Date()
                ),
                at: 0
            )
            return
        }
        Task {
            await approvalStore.approve(requestID: item.id)
            await refreshApprovalSnapshot()
        }
    }

    func denySelectedPending() {
        guard let item = selectedPending else { return }
        selectedPendingID = nil
        if isDemoSeeded {
            pendingApprovals.removeAll { $0.id == item.id }
            return
        }
        Task {
            await approvalStore.deny(requestID: item.id)
            await refreshApprovalSnapshot()
        }
    }

    func revokeSelectedApproved() {
        guard let client = selectedApproved else { return }
        selectedApprovedID = nil
        if isDemoSeeded {
            approvedClients.removeAll { $0.id == client.id }
            return
        }
        copiedClientTokens[client.id] = nil
        Task {
            await approvalStore.revoke(clientID: client.id)
            await refreshApprovalSnapshot()
        }
    }

    /// Copies the selected client's token, which it presents as its HTTP bearer token or in
    /// `AFTERTALK_MCP_CLIENT_TOKEN` for `aft mcp`, so AfterTalk recognizes it without asking again.
    /// The copy happens synchronously inside the menu action: the clipboard belongs to the ImGui
    /// context of the window being drawn, so a copy from a later task can be lost. Only the hash of
    /// a token is stored, so a token from an earlier launch cannot be shown again; copying then
    /// issues a new one and the old one stops working.
    func copySelectedApprovedToken() {
        guard let client = selectedApproved, !isDemoSeeded, !client.needsReapproval else { return }
        if let token = copiedClientTokens[client.id] {
            PlatformBridge.copyToClipboard(token)
            return
        }
        let token = MCPApprovalStore.makeClientToken()
        PlatformBridge.copyToClipboard(token)
        copiedClientTokens[client.id] = token
        Task {
            if await !approvalStore.assignClientToken(token, to: client.id) {
                copiedClientTokens[client.id] = nil
            }
            await refreshApprovalSnapshot()
        }
    }

    func clearActivity() {
        if isDemoSeeded {
            recentActivity.removeAll()
            return
        }
        Task {
            await approvalStore.clearActivity()
            await refreshApprovalSnapshot()
        }
    }

    func copySocketPath() {
        PlatformBridge.copyToClipboard(socketPath)
        socketPathCopied = true
        socketPathCopiedTask?.cancel()
        socketPathCopiedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.socketPathCopied = false
        }
    }
}

extension MCPBridgeService {
    var activityPresentation: MCPActivityPresentation {
        let subtitle: String
        if isListening {
            let pendingPart = pendingApprovals.isEmpty
                ? ""
                : ", \(PlatinumForm.plural(pendingApprovals.count, "pending approval"))"
            subtitle = "\(statusMessage), \(PlatinumForm.plural(approvedClients.count, "approved client"))\(pendingPart)"
        } else {
            subtitle = "Start the MCP server here or in Settings > MCP."
        }
        return MCPActivityPresentation(
            title: isListening ? "MCP Server is on." : "MCP Server is off.",
            subtitle: subtitle,
            emptyMessage: "No MCP tool calls recorded yet.",
            size: ImVec2(760, 400),
            position: nil,
            minSize: ImVec2(560, 280),
            columnWidths: (time: 62, client: 120, tool: 148)
        )
    }
}
