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

private struct PersistedMCPPreferences: Codable {
    var enabled: Bool
    var enableLocalHTTP: Bool
    var httpPort: String
    var readOnly: Bool
}

/// MainActor observable controller owning the live AfterTalkGUI MCP bridge.
@MainActor
final class MCPBridgeService {
    private static let defaultsKey = "AfterTalkGUI.MCPPreferences.v1"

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

    @State var selectedPendingIndex: Int32 = -1
    @State var selectedApprovedIndex: Int32 = -1
    @State var socketPathCopied: Bool = false
    @State var httpTokenCopied: Bool = false
    private(set) var startInvocationCount: Int = 0

    private let approvalStore: MCPApprovalStore
    private var unixListener: UnixSocketListener?
    private var httpServer: LocalMCPHTTPServer?
    private var guiBackend: GUIMCPBackend?
    private var lifecycleGeneration: UInt64 = 0
    private var lifecycleTask: Task<Void, Never>?
    private var socketPathCopiedTask: Task<Void, Never>?
    private var httpTokenCopiedTask: Task<Void, Never>?
    private var httpToken = ""
    private var isStartRequested: Bool = false
    private var notifiedPendingIDs: Set<UUID> = []
    var isDemoSeeded = false
    private weak var boundAppState: AppState?

    init() {
        self.approvalStore = MCPApprovalStore()
        loadPersistedConfig()
    }

    // MARK: - Persistence

    func loadPersistedConfig() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode(PersistedMCPPreferences.self, from: data) else {
            return
        }
        isEnabled = saved.enabled
        enableLocalHTTP = saved.enableLocalHTTP
        httpPort = saved.httpPort.isEmpty ? "\(LocalMCPHTTPServer.defaultPort)" : saved.httpPort
        readOnly = saved.readOnly
    }

    func persistConfig() {
        let prefs = PersistedMCPPreferences(
            enabled: isEnabled,
            enableLocalHTTP: enableLocalHTTP,
            httpPort: httpPort,
            readOnly: readOnly
        )
        if let data = try? JSONEncoder().encode(prefs) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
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

        isStartRequested = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        let previousTask = lifecycleTask

        lifecycleTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self, self.lifecycleGeneration == gen else { return }
            await self.stopInternal()
            guard self.lifecycleGeneration == gen else { return }

            await self.approvalStore.setOnChange { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.applyApprovalSnapshot(snapshot)
                }
            }
            guard self.lifecycleGeneration == gen else { return }

            var config = MCPConfiguration(
                serverName: "AfterTalk",
                serverVersion: "1.0.0",
                mode: .guiAttached,
                enabledProfiles: MCPProfile.defaultGUI,
                readOnly: ro,
                defaultInterface: appState.selectedInterfaceName.isEmpty ? nil : appState.selectedInterfaceName,
                useXPC: appState.shouldUseHelper(forInterface: appState.selectedInterfaceName),
                socketPath: path
            )
            config.volumeStateDirectory = AFPVolumeStateStore.defaultDirectory
            let backend = GUIMCPBackend(appState: appState, configuration: config)
            let store = self.approvalStore

            let listener = UnixSocketListener(socketPath: path)
            do {
                try await listener.start { [weak self] transport, transportDesc in
                    let (server, eventTask) = await MCPServerFactory.makeServer(
                        backend: backend,
                        approvalStore: store,
                        transportDescription: transportDesc
                    )
                    do {
                        try await server.start(transport: transport)
                        try? await server.waitUntilFinished()
                    } catch {
                        // Client disconnected or was rejected
                    }
                    eventTask.cancel()
                    await server.stop()
                    _ = self
                }
                guard self.lifecycleGeneration == gen else {
                    await listener.stop()
                    await backend.shutdown()
                    return
                }
                self.guiBackend = backend
                self.unixListener = listener
                self.isListening = true
            } catch {
                await backend.shutdown()
                guard self.lifecycleGeneration == gen else { return }
                self.isStartRequested = false
                self.errorMessage = "Could not start MCP Unix socket: \(error.localizedDescription)"
                self.statusMessage = "MCP Server failed to start."
                return
            }

            if desiredHTTP {
                let http = LocalMCPHTTPServer(
                    bindHost: "127.0.0.1",
                    port: max(1, min(65535, desiredPort)),
                    bearerToken: self.currentHTTPToken(),
                    makeServer: { transportDesc in
                        let (srv, _) = await MCPServerFactory.makeServer(
                            backend: backend,
                            approvalStore: store,
                            transportDescription: transportDesc
                        )
                        return srv
                    }
                )
                do {
                    try await http.start()
                    guard self.lifecycleGeneration == gen else {
                        await http.stop()
                        await self.stopInternal()
                        return
                    }
                    self.httpServer = http
                    self.boundHTTPPort = await http.boundPort
                    self.isHTTPListening = true
                } catch {
                    guard self.lifecycleGeneration == gen else {
                        await self.stopInternal()
                        return
                    }
                    self.errorMessage = "Unix socket active, but HTTP failed on port \(desiredPort): \(error.localizedDescription)"
                }
            }

            guard self.lifecycleGeneration == gen else {
                await self.stopInternal()
                return
            }
            self.updateStatusLine()
            await self.refreshApprovalSnapshot()
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop && isEnabled {
            isEnabled = false
            persistConfig()
        }
        isStartRequested = false
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        let previousTask = lifecycleTask

        lifecycleTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self, self.lifecycleGeneration == gen else { return }
            await self.stopInternal()
        }
    }

    private func stopInternal() async {
        if let listener = unixListener {
            await listener.stop()
            unixListener = nil
        }
        if let http = httpServer {
            await http.stop()
            httpServer = nil
        }
        if let backend = guiBackend {
            await backend.shutdown()
            guiBackend = nil
        }
        isListening = false
        isHTTPListening = false
        boundHTTPPort = 0
        statusMessage = "MCP Server is off."
    }

    func restartIfRunning() {
        guard (isListening || isStartRequested), let appState = boundAppState else { return }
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
                body: "\(item.displayName) wants to connect via \(item.transportDescription). Open Settings → MCP to approve."
            )
        }
        pendingApprovals = snap.pendingApprovals
        approvedClients = snap.approvedClients
        recentActivity = snap.recentActivity
        if Int(selectedPendingIndex) >= pendingApprovals.count {
            selectedPendingIndex = pendingApprovals.isEmpty ? -1 : Int32(pendingApprovals.count - 1)
        }
        if Int(selectedApprovedIndex) >= approvedClients.count {
            selectedApprovedIndex = approvedClients.isEmpty ? -1 : Int32(approvedClients.count - 1)
        }
    }

    func approveSelectedPending() {
        let idx = Int(selectedPendingIndex)
        guard idx >= 0, idx < pendingApprovals.count else { return }
        let item = pendingApprovals[idx]
        if isDemoSeeded {
            pendingApprovals.remove(at: idx)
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
            selectedPendingIndex = pendingApprovals.isEmpty ? -1 : 0
            return
        }
        Task {
            await approvalStore.approve(requestID: item.id)
            await refreshApprovalSnapshot()
        }
    }

    func denySelectedPending() {
        let idx = Int(selectedPendingIndex)
        guard idx >= 0, idx < pendingApprovals.count else { return }
        let item = pendingApprovals[idx]
        if isDemoSeeded {
            pendingApprovals.remove(at: idx)
            selectedPendingIndex = pendingApprovals.isEmpty ? -1 : 0
            return
        }
        Task {
            await approvalStore.deny(requestID: item.id)
            await refreshApprovalSnapshot()
        }
    }

    func revokeSelectedApproved() {
        let idx = Int(selectedApprovedIndex)
        guard idx >= 0, idx < approvedClients.count else { return }
        let client = approvedClients[idx]
        if isDemoSeeded {
            approvedClients.remove(at: idx)
            selectedApprovedIndex = approvedClients.isEmpty ? -1 : 0
            return
        }
        Task {
            await approvalStore.revoke(clientID: client.id)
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
