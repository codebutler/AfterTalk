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
// - Implements `GUIMCPBackend` wrapping `StandaloneMCPBackend` (zero protocol
//   duplication) while exposing live `AfterTalkGUI` state via `MCPInspectable`,
//   live `gui_dispatch` actions, live Metal/SDL screenshots, live `packetMonitor`
//   ring buffer, and live GUI-managed background services.

import Foundation
import Logging
import MCP
import AfterTalkClient
import AfterTalkMCP
import AFPProtocol
import AppleTalkCore
import AppleTalkRouter
import RetroProxy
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
    @State var copyFeedback: String = ""
    private(set) var startInvocationCount: Int = 0

    private let approvalStore: MCPApprovalStore
    private var unixListener: UnixSocketListener?
    private var httpServer: LocalMCPHTTPServer?
    private var guiBackend: GUIMCPBackend?
    private var lifecycleGeneration: UInt64 = 0
    private var lifecycleTask: Task<Void, Never>?
    private var isStartRequested: Bool = false
    private var notifiedPendingIDs: Set<UUID> = []
    private var isDemoSeeded = false
    private weak var boundAppState: AppState?

    init() {
        self.approvalStore = MCPApprovalStore()
        loadPersistedConfig()
    }

    // MARK: - Persistence

    private func loadPersistedConfig() {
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

            let config = MCPConfiguration(
                serverName: "AfterTalk",
                serverVersion: "1.0.0",
                mode: .guiAttached,
                enabledProfiles: MCPProfile.defaultGUI,
                readOnly: ro,
                defaultInterface: appState.selectedInterfaceName.isEmpty ? nil : appState.selectedInterfaceName,
                useXPC: appState.shouldUseHelper(forInterface: appState.selectedInterfaceName),
                socketPath: path
            )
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
                    bearerToken: nil,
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

    private func updateStatusLine() {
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
        statusMessage = parts.joined(separator: " · ")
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

    /// Generates a ready-to-paste Claude Desktop / Cursor MCP JSON snippet and copies it.
    func copyClientConfigJSON() {
        let cmdPath = CLIPathResolver.resolvedMCPCommandPath(
            bundlePath: Bundle.main.bundlePath,
            executablePath: Bundle.main.executablePath ?? ""
        )
        PlatformBridge.copyToClipboard(SetupWizardDefaults.mcpClientConfigJSON(command: cmdPath))
        copyFeedback = "Copied MCP config JSON to clipboard."
    }

    func copySocketPath() {
        PlatformBridge.copyToClipboard(socketPath)
        copyFeedback = "Copied socket path to clipboard."
    }

    // MARK: - QA Screenshot Demo Seeding

    func seedDemo(active: Bool) {
        isDemoSeeded = true
        isEnabled = true
        isListening = active
        enableLocalHTTP = active
        isHTTPListening = active
        boundHTTPPort = active ? 8748 : 0
        httpPort = "8748"
        readOnly = false
        errorMessage = ""
        copyFeedback = ""
        updateStatusLine()

        if active {
            let now = Date()
            pendingApprovals = [
                PendingMCPApproval(
                    clientID: "cursor",
                    displayName: "Cursor",
                    version: "0.49.0",
                    transportDescription: "Unix socket (aft mcp)",
                    requestedAt: now.addingTimeInterval(-14)
                ),
            ]
            approvedClients = [
                ApprovedMCPClient(
                    id: "claude-desktop",
                    displayName: "Claude Desktop",
                    version: "1.2.0",
                    approvedAt: now.addingTimeInterval(-86400 * 3),
                    lastSeenAt: now.addingTimeInterval(-42)
                ),
                ApprovedMCPClient(
                    id: "claude-code",
                    displayName: "Claude Code",
                    version: "1.0.24",
                    approvedAt: now.addingTimeInterval(-3600 * 5),
                    lastSeenAt: now.addingTimeInterval(-5)
                ),
            ]
            recentActivity = [
                MCPActivityEntry(
                    timestamp: now.addingTimeInterval(-5),
                    clientName: "Claude Code",
                    operation: "afp_transfer",
                    detail: "SimpleText.bin -> Mac9:Applications",
                    succeeded: true
                ),
                MCPActivityEntry(
                    timestamp: now.addingTimeInterval(-18),
                    clientName: "Claude Code",
                    operation: "talk_packets",
                    detail: "protocol=AFP,ASP · 24 packets",
                    succeeded: true
                ),
                MCPActivityEntry(
                    timestamp: now.addingTimeInterval(-42),
                    clientName: "Claude Desktop",
                    operation: "ppc_send_event",
                    detail: "Finder (Mac9) · aevt/oapp",
                    succeeded: true
                ),
                MCPActivityEntry(
                    timestamp: now.addingTimeInterval(-95),
                    clientName: "Claude Desktop",
                    operation: "gui_get_state",
                    detail: "path=/windows",
                    succeeded: true
                ),
            ]
            selectedPendingIndex = 0
            selectedApprovedIndex = -1
        } else {
            pendingApprovals = []
            approvedClients = []
            recentActivity = []
            selectedPendingIndex = -1
            selectedApprovedIndex = -1
        }
    }

    func clearDemo() {
        isDemoSeeded = false
        pendingApprovals = []
        approvedClients = []
        recentActivity = []
        selectedPendingIndex = -1
        selectedApprovedIndex = -1
        isListening = false
        isHTTPListening = false
        boundHTTPPort = 0
        loadPersistedConfig()
        updateStatusLine()
    }
}

// MARK: - Live GUI-Attached MCP Backend

/// Live `AfterTalkMCPBackend` hosted inside `AfterTalkGUI`.
///
/// Wraps ``StandaloneMCPBackend`` for all protocol execution (zero code duplication)
/// while adding live `MCPInspectable` GUI state, `gui_dispatch`, Retina screenshots,
/// live `packetMonitor` access, and live visibility into GUI-managed services & sessions.
final class GUIMCPBackend: AfterTalkMCPBackend, @unchecked Sendable {
    typealias Value = MCP.Value
    public let configuration: MCPConfiguration
    public let eventBus: MCPEventBus
    public var coordinator: MachineCoordinator { standalone.coordinator }

    private weak var appState: AppState?
    private let standalone: StandaloneMCPBackend
    private let aliasLock = NSLock()
    private var guiServiceAliases: [String: String] = [:]

    init(appState: AppState, configuration: MCPConfiguration) {
        self.appState = appState
        self.configuration = configuration
        let bus = MCPEventBus()
        self.eventBus = bus
        self.standalone = StandaloneMCPBackend(configuration: configuration, eventBus: bus)
    }

    private func resolveGUIServiceID(_ serviceID: String) -> String? {
        if serviceID.hasPrefix("gui:") { return serviceID }
        return aliasLock.withLock { guiServiceAliases[serviceID] }
    }

    private func registerAlias(_ customID: String?, for canonicalGUIID: String) -> String {
        guard let customID, !customID.isEmpty, customID != canonicalGUIID else {
            return canonicalGUIID
        }
        aliasLock.withLock { guiServiceAliases[customID] = canonicalGUIID }
        return customID
    }

    private func clearAliases(for canonicalGUIID: String) {
        aliasLock.withLock {
            guiServiceAliases = guiServiceAliases.filter { $0.value != canonicalGUIID }
        }
    }

    func shutdown() async {
        await standalone.shutdown()
    }

    // MARK: - Capabilities & Discovery

    func capabilitiesSnapshot() async -> Value {
        let base = await standalone.capabilitiesSnapshot()
        guard case .object(var dict) = base else { return base }
        dict["gui_attached"] = .bool(true)
        dict["mode"] = .string(MCPRuntimeMode.guiAttached.rawValue)
        return .object(dict)
    }

    func listInterfaces() async -> Value {
        await standalone.listInterfaces()
    }

    func savedServersSnapshot() async -> Value {
        await standalone.savedServersSnapshot()
    }

    func listZones(transport: TransportSpec?, localOnly: Bool, timeoutSeconds: Double) async throws -> Value {
        try await standalone.listZones(transport: transport, localOnly: localOnly, timeoutSeconds: timeoutSeconds)
    }

    func discoverNetwork(
        transport: TransportSpec?,
        nbpObject: String?,
        nbpType: String?,
        zone: String?,
        probeAFP: Bool,
        groupByMachine: Bool,
        timeoutSeconds: Double
    ) async throws -> Value {
        try await standalone.discoverNetwork(
            transport: transport,
            nbpObject: nbpObject,
            nbpType: nbpType,
            zone: zone,
            probeAFP: probeAFP,
            groupByMachine: groupByMachine,
            timeoutSeconds: timeoutSeconds
        )
    }

    func probeTarget(target: String, transport: TransportSpec?, checks: [String]?, pingCount: Int, payloadSize: Int) async throws -> Value {
        try await standalone.probeTarget(target: target, transport: transport, checks: checks, pingCount: pingCount, payloadSize: payloadSize)
    }

    func networkTopologySnapshot() async -> Value {
        await standalone.networkTopologySnapshot()
    }

    // MARK: - Packet Inspector

    func sniffPackets(
        transport: TransportSpec?,
        protocols: [String]?,
        maxPackets: Int,
        durationSeconds: Double,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value {
        try await standalone.sniffPackets(
            transport: transport,
            protocols: protocols,
            maxPackets: maxPackets,
            durationSeconds: durationSeconds,
            includeHex: includeHex,
            redactCredentials: redactCredentials
        )
    }

    func queryPackets(
        packetID: String?,
        protocols: [String]?,
        search: String?,
        source: String?,
        destination: String?,
        sinceID: UInt64?,
        limit: Int,
        includeDetails: Bool,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value {
        // Prefer the live GUI Packet Monitor buffer whenever it has captured packets or is actively capturing
        let guiState = await MainActor.run { [weak appState] () -> (active: Bool, packets: [DecodedAppleTalkPacket], total: UInt64, selectedID: UInt64?, iface: String, mode: String)? in
            guard let appState else { return nil }
            let pm = appState.packetMonitor
            guard pm.isCapturing || !pm.packets.isEmpty else { return nil }
            return (pm.isCapturing, pm.packets, pm.totalCapturedCount, pm.selectedPacketID, pm.activeInterface, pm.captureModeLabel)
        }

        if let guiState {
            if let pidStr = packetID {
                let targetID: UInt64?
                if pidStr.lowercased() == "selected" {
                    targetID = guiState.selectedID
                } else {
                    targetID = UInt64(pidStr)
                }
                guard let id = targetID, let pkt = guiState.packets.first(where: { $0.id == id }) else {
                    throw AfterTalkMCPError.invalidArgument("Packet '\(pidStr)' not found in AfterTalkGUI Packet Monitor.")
                }
                return StandaloneMCPBackend.encodePacket(pkt, includeDetails: true, includeHex: true, redactCredentials: redactCredentials)
            }

            let protoSet: Set<AppleTalkPacketProtocol> = {
                guard let protocols, !protocols.isEmpty else { return [] }
                return AppleTalkPacketProtocol.parseFilterList(protocols.joined(separator: ",")).protocols
            }()
            let query = search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let srcFilter = source?.lowercased()
            let dstFilter = destination?.lowercased()

            let matched = guiState.packets.filter { pkt in
                if let since = sinceID, pkt.id <= since { return false }
                if !protoSet.isEmpty && !protoSet.contains(pkt.protocolKind) { return false }
                if !query.isEmpty && !pkt.matches(protocols: [], searchQuery: query) { return false }
                if let src = srcFilter, !pkt.sourceAddress.lowercased().contains(src) { return false }
                if let dst = dstFilter, !pkt.destinationAddress.lowercased().contains(dst) { return false }
                return true
            }
            let capped = Array(matched.suffix(max(1, min(limit, 500))))
            return .object([
                "source": .string("gui_packet_monitor"),
                "is_capturing": .bool(guiState.active),
                "interface": .string(guiState.iface),
                "mode": .string(guiState.mode),
                "total_captured": .int(Int(guiState.total)),
                "selected_packet_id": guiState.selectedID.map { .int(Int($0)) } ?? .null,
                "returned_count": .int(capped.count),
                "packets": .array(capped.map {
                    StandaloneMCPBackend.encodePacket($0, includeDetails: includeDetails, includeHex: includeHex, redactCredentials: redactCredentials)
                }),
            ])
        }

        return try await standalone.queryPackets(
            packetID: packetID,
            protocols: protocols,
            search: search,
            source: source,
            destination: destination,
            sinceID: sinceID,
            limit: limit,
            includeDetails: includeDetails,
            includeHex: includeHex,
            redactCredentials: redactCredentials
        )
    }

    func decodeRawPacket(data: String, layer: String, redactCredentials: Bool) throws -> Value {
        try standalone.decodeRawPacket(data: data, layer: layer, redactCredentials: redactCredentials)
    }

    func packetsResourceSnapshot() async -> Value {
        let guiSnap = await MainActor.run { [weak appState] () -> Value? in
            guard let appState else { return nil }
            let pm = appState.packetMonitor
            guard pm.isCapturing || !pm.packets.isEmpty else { return nil }
            let recent = pm.packets.suffix(50).map {
                StandaloneMCPBackend.encodePacket($0, includeDetails: false, includeHex: false, redactCredentials: true)
            }
            return .object([
                "source": .string("gui_packet_monitor"),
                "is_capturing": .bool(pm.isCapturing),
                "interface": .string(pm.activeInterface),
                "mode": .string(pm.captureModeLabel),
                "total_captured": .int(Int(pm.totalCapturedCount)),
                "buffered_count": .int(pm.packets.count),
                "selected_packet_id": pm.selectedPacketID.map { .int(Int($0)) } ?? .null,
                "recent_packets": .array(recent),
            ])
        }
        if let guiSnap { return guiSnap }
        return await standalone.packetsResourceSnapshot()
    }

    // MARK: - AFP Sessions & File Operations (delegated + GUI session visibility)

    func sessionsSnapshot() async -> Value {
        let base = await standalone.sessionsSnapshot()
        let guiWindows = await MainActor.run { [weak appState] () -> [Value] in
            guard let appState else { return [] }
            return appState.browserSessions.filter(\.isOpen).map { s in
                .object([
                    "window_id": .string(s.id.uuidString),
                    "server_name": .string(s.serverName),
                    "volume": .string(s.volumeName),
                    "path": .string("/" + s.pathComponents.joined(separator: "/")),
                    "read_only": .bool(s.isReadOnly),
                    "item_count": .int(s.items.count),
                    "selected_count": .int(s.selectedNodeIDs.count),
                ])
            }
        }
        guard case .object(var dict) = base else { return base }
        dict["gui_finder_windows"] = .array(guiWindows)
        return .object(dict)
    }

    func sessionMessagesSnapshot(sessionID: String) async throws -> Value {
        try await standalone.sessionMessagesSnapshot(sessionID: sessionID)
    }

    func connectAFP(savedServer: String?, transport: TransportSpec?, credentials: CredentialRef?, volume: String?, readOnly: Bool?, openInGUI: Bool) async throws -> Value {
        try await standalone.connectAFP(savedServer: savedServer, transport: transport, credentials: credentials, volume: volume, readOnly: readOnly, openInGUI: openInGUI)
    }

    func disconnectAFP(sessionID: String) async throws -> Value {
        try await standalone.disconnectAFP(sessionID: sessionID)
    }

    func manageVolumes(sessionID: String, action: String, volume: String?, volumePasswordEnv: String?) async throws -> Value {
        try await standalone.manageVolumes(sessionID: sessionID, action: action, volume: volume, volumePasswordEnv: volumePasswordEnv)
    }

    func listFiles(target: FileTarget, includeHidden: Bool) async throws -> Value {
        try await standalone.listFiles(target: target, includeHidden: includeHidden)
    }

    func statFile(target: FileTarget, includeRecursiveSize: Bool) async throws -> Value {
        try await standalone.statFile(target: target, includeRecursiveSize: includeRecursiveSize)
    }

    func readFile(target: FileTarget, fork: String, encoding: String, offset: Int?, length: Int?) async throws -> Value {
        try await standalone.readFile(target: target, fork: fork, encoding: encoding, offset: offset, length: length)
    }

    func writeFile(sessionID: String, volume: String?, path: String, content: String, encoding: String, fileType: String?, creator: String?, overwrite: Bool, createParents: Bool) async throws -> Value {
        try await standalone.writeFile(sessionID: sessionID, volume: volume, path: path, content: content, encoding: encoding, fileType: fileType, creator: creator, overwrite: overwrite, createParents: createParents)
    }

    func transferFile(
        source: FileTarget,
        destination: FileTarget,
        preserveMetadata: Bool,
        createParents: Bool,
        clearHasBeenInited: Bool,
        progress: MCPProgressReporter?
    ) async throws -> Value {
        try await standalone.transferFile(
            source: source,
            destination: destination,
            preserveMetadata: preserveMetadata,
            createParents: createParents,
            clearHasBeenInited: clearHasBeenInited,
            progress: progress
        )
    }

    func transfersSnapshot() async -> Value {
        await standalone.transfersSnapshot()
    }

    func manageEntry(sessionID: String, action: String, path: String, destination: String?, volume: String?, recursive: Bool) async throws -> Value {
        try await standalone.manageEntry(sessionID: sessionID, action: action, path: path, destination: destination, volume: volume, recursive: recursive)
    }

    // MARK: - Classic Mac Metadata, Resources, Icons & Archives

    func macMetadata(action: String, target: FileTarget, fileType: String?, creator: String?) async throws -> Value {
        try await standalone.macMetadata(action: action, target: target, fileType: fileType, creator: creator)
    }

    func listResources(target: FileTarget, resourceType: String?) async throws -> Value {
        try await standalone.listResources(target: target, resourceType: resourceType)
    }

    func readResource(target: FileTarget, resourceType: String, resourceID: Int16, format: String) async throws -> (payload: Value, mediaContent: [Tool.Content]) {
        try await standalone.readResource(target: target, resourceType: resourceType, resourceID: resourceID, format: format)
    }

    func getIcon(target: FileTarget?, sessionID: String?, creator: String?, fileType: String?, size: Int) async throws -> (payload: Value, pngData: Data) {
        try await standalone.getIcon(target: target, sessionID: sessionID, creator: creator, fileType: fileType, size: size)
    }

    func encodeArchive(source: FileTarget, outputLocalPath: String, format: String) async throws -> Value {
        try await standalone.encodeArchive(source: source, outputLocalPath: outputLocalPath, format: format)
    }

    // MARK: - Printing

    func queryPrinters(printer: String?, transport: TransportSpec?, zone: String?, printerTypes: [String]?, queryStatus: Bool) async throws -> Value {
        try await standalone.queryPrinters(printer: printer, transport: transport, zone: zone, printerTypes: printerTypes, queryStatus: queryStatus)
    }

    func sendPrintJob(printer: String, localPath: String?, textContent: String?, postscriptContent: String?, printerType: String?, transport: TransportSpec?, zone: String?) async throws -> Value {
        try await standalone.sendPrintJob(printer: printer, localPath: localPath, textContent: textContent, postscriptContent: postscriptContent, printerType: printerType, transport: transport, zone: zone)
    }

    // MARK: - Managed Services (GUI-Mirrored Live Controllers + Standalone Fallback)

    private static func canonicalGUIServiceID(for kind: String) -> String? {
        switch kind.lowercased() {
        case "afp_server": return "gui:file_sharing"
        case "print_server", "print", "lpr": return "gui:print_sharing"
        case "router": return "gui:router"
        case "macip": return "gui:macip"
        case "time_server": return "gui:time_server"
        case "netboot": return "gui:netboot"
        case "retro_proxy": return "gui:retro_proxy"
        case "arap": return "gui:arap"
        case "packet_monitor": return "gui:packet_monitor"
        default: return nil
        }
    }

    private static func canonicalKind(for kind: String?) -> String? {
        guard let k = kind?.lowercased(), !k.isEmpty else { return nil }
        if k == "lpr" || k == "print" { return "print_server" }
        return k
    }

    func listServices(kind: String?) async -> Value {
        let filterKind = Self.canonicalKind(for: kind)
        let base = await standalone.listServices(kind: filterKind)
        let guiServices = await MainActor.run { [weak appState] () -> [(id: String, kind: String, running: Bool)] in
            guard let appState else { return [] }
            let all: [(id: String, kind: String, running: Bool)] = [
                ("gui:file_sharing", "afp_server", appState.fileSharingService.isRunning),
                ("gui:print_sharing", "print_server", appState.printSharingService.isRunning),
                ("gui:router", "router", appState.routerService.isRunning),
                ("gui:macip", "macip", appState.macIPGatewayService.isRunning),
                ("gui:time_server", "time_server", appState.timeServerService.isRunning),
                ("gui:netboot", "netboot", appState.netBootService.isRunning),
                ("gui:retro_proxy", "retro_proxy", appState.retroProxyService.isAnyRunning),
                ("gui:arap", "arap", appState.arapService.isRunning),
                ("gui:packet_monitor", "packet_monitor", appState.packetMonitor.isCapturing),
            ]
            return all.filter { filterKind == nil || $0.kind == filterKind }
        }

        let guiValues: [Value] = guiServices.map { svc in
            .object([
                "service_id": .string(svc.id),
                "kind": .string(svc.kind),
                "managed_by": .string("gui"),
                "is_running": .bool(svc.running),
                "snapshot_uri": .string("aftertalk://services/\(svc.id)/snapshot"),
            ])
        }

        guard case .object(var dict) = base else { return base }
        var combined = dict["services"]?.arrayValue ?? []
        for svc in guiServices where svc.running {
            combined.append(.object([
                "service_id": .string(svc.id),
                "kind": .string(svc.kind),
                "managed_by": .string("gui"),
                "state": .string("running"),
                "snapshot_uri": .string("aftertalk://services/\(svc.id)/snapshot"),
            ]))
        }
        dict["count"] = .int(combined.count)
        dict["services"] = .array(combined)
        dict["gui_services"] = .array(guiValues)
        return .object(dict)
    }

    func startService(kind: String, config: [String: Value]?, serviceID: String?) async throws -> Value {
        let lowerKind = kind.lowercased()
        guard let guiID = Self.canonicalGUIServiceID(for: lowerKind),
              let appState else {
            return try await standalone.startService(kind: kind, config: config, serviceID: serviceID)
        }

        let cfg = config ?? [:]
        let hasConfig = !cfg.isEmpty

        // Check if this GUI service is already running
        let alreadyRunning = await MainActor.run { () -> Bool in
            switch guiID {
            case "gui:file_sharing": return appState.fileSharingService.isRunning
            case "gui:print_sharing": return appState.printSharingService.isRunning
            case "gui:router": return appState.routerService.isRunning
            case "gui:macip": return appState.macIPGatewayService.isRunning
            case "gui:time_server": return appState.timeServerService.isRunning
            case "gui:netboot": return appState.netBootService.isRunning
            case "gui:retro_proxy":
                let wantTLS = cfg["enable_tls_bridge"]?.boolValue == true
                return appState.retroProxyService.isHTTPRunning && (!wantTLS || appState.retroProxyService.isTLSRunning)
            case "gui:arap": return appState.arapService.isRunning
            case "gui:packet_monitor": return appState.packetMonitor.isCapturing
            default: return false
            }
        }

        if alreadyRunning {
            if !hasConfig {
                let effectiveID = registerAlias(serviceID, for: guiID)
                return try await serviceStatus(serviceID: effectiveID)
            }
            // A GUI service is already active and caller provided custom config:
            // fall back to standalone so we don't clobber an active user-started GUI service.
            return try await standalone.startService(kind: kind, config: config, serviceID: serviceID)
        }

        // Configure and start the live AfterTalkGUI service controller so it mirrors
        // directly into AfterTalkGUI's Platinum Monitor windows.
        try await MainActor.run {
            switch guiID {
            case "gui:file_sharing":
                let svc = appState.fileSharingService
                var enableAT = true
                var allowEphemeral = false
                if hasConfig {
                    if let name = cfg["server_name"]?.stringValue, !name.isEmpty {
                        svc.serverName = name
                    }
                    if let volArray = cfg["volumes"]?.arrayValue, !volArray.isEmpty {
                        var mapped: [SharedVolumeConfig] = []
                        var anyReadOnly = false
                        for v in volArray {
                            guard let obj = v.objectValue,
                                  let localPath = obj["local_path"]?.stringValue,
                                  let volName = obj["name"]?.stringValue else {
                                throw AfterTalkMCPError.invalidArgument("Each volume entry requires 'local_path' and 'name'.")
                            }
                            if obj["read_only"]?.boolValue == true { anyReadOnly = true }
                            mapped.append(SharedVolumeConfig(
                                name: volName,
                                path: MCPPathNormalizer.expandLocalPath(localPath)
                            ))
                        }
                        svc.volumes = mapped
                        svc.selectedVolumeIndex = 0
                        if cfg["read_only"] == nil {
                            svc.readOnly = anyReadOnly
                        }
                    }
                    enableAT = cfg["enable_appletalk"]?.boolValue ?? false
                    svc.enableTCP = cfg["enable_tcp"]?.boolValue ?? true
                    if let tcpPort = cfg["tcp_port"]?.intValue {
                        svc.tcpPort = "\(tcpPort)"
                        if tcpPort == 0 { allowEphemeral = true }
                    }
                    if let iface = cfg["interface"]?.stringValue, !iface.isEmpty {
                        svc.selectedInterface = iface
                    }
                    if let allowGuest = cfg["allow_guest"]?.boolValue {
                        svc.allowGuest = allowGuest
                    }
                    if let readOnly = cfg["read_only"]?.boolValue {
                        svc.readOnly = readOnly
                    }
                    if let bonjour = cfg["enable_bonjour"]?.boolValue {
                        svc.enableBonjour = bonjour
                    }
                    if let slp = cfg["enable_slp"]?.boolValue {
                        svc.enableSLP = slp
                    }
                    if let authUser = cfg["auth_user"]?.stringValue {
                        svc.authUsername = authUser.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if cfg["allow_guest"]?.boolValue == true {
                        svc.authUsername = ""
                    }
                    if let authPass = cfg["auth_pass"]?.stringValue {
                        svc.authPassword = authPass
                    } else if let envName = cfg["auth_pass_env"]?.stringValue {
                        svc.authPassword = ProcessInfo.processInfo.environment[envName] ?? ""
                    }
                    svc.allowChangePassword = cfg["allow_change_password"]?.boolValue ?? false
                }
                let iface = svc.selectedInterface.isEmpty ? appState.selectedInterfaceName : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface),
                    enableAppleTalk: enableAT,
                    allowEphemeralPort: allowEphemeral
                )

            case "gui:retro_proxy":
                let svc = appState.retroProxyService
                var allowEphemeral = false
                if hasConfig {
                    if let host = cfg["bind_host"]?.stringValue, !host.isEmpty {
                        svc.httpBindHost = host
                    }
                    if let port = cfg["http_port"]?.intValue {
                        svc.httpPort = "\(port)"
                        if port == 0 { allowEphemeral = true }
                    }
                    if let modeStr = cfg["mode"]?.stringValue,
                       let mode = RetroTransformMode(rawValue: modeStr),
                       let idx = RetroTransformMode.allCases.firstIndex(of: mode) {
                        svc.transformModeIndex = Int32(idx)
                    }
                    if let upgrade = cfg["upgrade_http_to_https"]?.boolValue {
                        svc.upgradeHTTPToHTTPS = upgrade
                    }
                    if let transcode = cfg["transcode_modern_images"]?.boolValue {
                        svc.transcodeModernImages = transcode
                    }
                    if let wb = cfg["wayback_date"]?.stringValue {
                        svc.waybackDate = wb
                    }
                }
                if !svc.isHTTPRunning && !svc.isHTTPStarting {
                    svc.startHTTPProxy(allowEphemeralPort: allowEphemeral)
                }
                if cfg["enable_tls_bridge"]?.boolValue == true && !svc.isTLSRunning && !svc.isTLSStarting {
                    svc.startTLSBridge()
                }

            case "gui:print_sharing":
                let svc = appState.printSharingService
                var allowEphemeral = false
                if hasConfig || lowerKind == "lpr" {
                    if let name = cfg["printer_name"]?.stringValue, !name.isEmpty {
                        svc.printerName = name
                    }
                    if let iface = cfg["interface"]?.stringValue, !iface.isEmpty {
                        svc.selectedInterface = iface
                    }
                    if let outDir = cfg["output_dir"]?.stringValue, !outDir.isEmpty {
                        svc.outputDirectory = MCPPathNormalizer.expandLocalPath(outDir)
                    }
                    if let mode = cfg["output_mode"]?.stringValue?.lowercased() {
                        switch mode {
                        case "pdf": svc.destinationKind = PrintDestinationKind.savePDF.rawValue
                        case "png": svc.destinationKind = PrintDestinationKind.savePNG.rawValue
                        case "postscript", "raw": svc.destinationKind = PrintDestinationKind.savePostScript.rawValue
                        case "cups":
                            svc.destinationKind = PrintDestinationKind.cupsPrinter.rawValue
                            if let cups = cfg["cups_printer"]?.stringValue { svc.cupsPrinterName = cups }
                        default: break
                        }
                    }
                    let defaultEnablePAP = (lowerKind != "lpr")
                    let enablePAP = cfg["enable_pap"]?.boolValue ?? defaultEnablePAP
                    if !enablePAP {
                        svc.enableLaserWriter = false
                        svc.enableImageWriterII = false
                        svc.enableImageWriterLQ = false
                        svc.enableDeskWriter = false
                        svc.enableStyleWriter = false
                    } else if svc.enabledPrinterTypes.isEmpty {
                        svc.enableLaserWriter = true
                    }
                    let lprObj = cfg["lpr"]?.objectValue
                    if let enableLPR = lprObj?["enabled"]?.boolValue ?? cfg["enable_lpr"]?.boolValue {
                        svc.enableLPR = enableLPR
                    } else if lowerKind == "lpr" {
                        svc.enableLPR = true
                    }
                    if let lprPort = lprObj?["port"]?.intValue ?? cfg["lpr_port"]?.intValue {
                        svc.lprPort = "\(lprPort)"
                        if lprPort == 0 { allowEphemeral = true }
                    }
                }
                let iface = svc.selectedInterface.isEmpty ? appState.selectedInterfaceName : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface),
                    allowEphemeralPort: allowEphemeral
                )

            case "gui:time_server":
                let svc = appState.timeServerService
                var allowEphemeral = false
                if hasConfig {
                    if let tl = cfg["enable_timelord"]?.boolValue { svc.enableTimeLord = tl }
                    if let sntp = cfg["enable_sntp"]?.boolValue { svc.enableSNTP = sntp }
                    if let port = cfg["sntp_port"]?.intValue {
                        svc.sntpPortText = "\(port)"
                        if port == 0 { allowEphemeral = true }
                    }
                    if let name = cfg["name"]?.stringValue, !name.isEmpty { svc.serverName = name }
                    if let iface = cfg["interface"]?.stringValue, !iface.isEmpty { svc.selectedInterface = iface }
                }
                let iface = svc.selectedInterface.isEmpty ? appState.selectedInterfaceName : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface),
                    allowEphemeralPort: allowEphemeral
                )

            case "gui:arap":
                let svc = appState.arapService
                if hasConfig {
                    if let tcp = cfg["enable_tcp"]?.boolValue { svc.enableTCP = tcp }
                    if let port = cfg["tcp_port"]?.intValue { svc.tcpPortText = "\(port)" }
                    if let serial = cfg["serial_device"]?.stringValue, !serial.isEmpty {
                        svc.enableSerial = true
                        svc.serialDevicePath = serial
                    }
                    if let enableSerial = cfg["enable_serial"]?.boolValue { svc.enableSerial = enableSerial }
                    if let zone = cfg["zone"]?.stringValue, !zone.isEmpty { svc.zoneName = zone }
                    if let name = cfg["server_name"]?.stringValue, !name.isEmpty { svc.serverName = name }
                    if let net = cfg["network"]?.intValue { svc.networkText = "\(net)" }
                    if let guest = cfg["allow_guest"]?.boolValue { svc.allowGuest = guest }
                    if let user = cfg["auth_user"]?.stringValue { svc.registeredUsername = user }
                    if let pass = cfg["auth_pass"]?.stringValue { svc.registeredPassword = pass }
                }
                svc.start(attachedRouter: appState.routerService.activeRouter)

            case "gui:netboot":
                let svc = appState.netBootService
                if hasConfig {
                    if let dir = cfg["images_dir"]?.stringValue, !dir.isEmpty {
                        svc.imagesDirectory = MCPPathNormalizer.expandLocalPath(dir)
                    }
                    if let ip = cfg["server_ip"]?.stringValue, !ip.isEmpty { svc.serverIPText = ip }
                    if let name = cfg["server_name"]?.stringValue, !name.isEmpty { svc.serverName = name }
                    if let p = cfg["tftp_port"]?.intValue { svc.tftpPortText = "\(p)" }
                    if let p = cfg["bsdp_port"]?.intValue { svc.bsdpPortText = "\(p)" }
                    if let p = cfg["afp_port"]?.intValue { svc.afpPortText = "\(p)" }
                    if let startAFP = cfg["start_afp_server"]?.boolValue { svc.startAFPServer = startAFP }
                }
                svc.start()

            case "gui:router":
                let svc = appState.routerService
                if let portSpecs = cfg["ports"]?.arrayValue, !portSpecs.isEmpty {
                    var drafts: [RouterPortDraft] = []
                    for p in portSpecs {
                        let parsed: RouterPortConfig
                        if let specStr = p.stringValue {
                            parsed = try RouterPortConfig.parseCLISpec(specStr)
                        } else if let obj = p.objectValue, let specStr = obj["spec"]?.stringValue {
                            parsed = try RouterPortConfig.parseCLISpec(specStr)
                        } else if let obj = p.objectValue, let peer = obj["aurp_peer"]?.stringValue {
                            let lp = UInt16(obj["local_port"]?.intValue ?? Int(AURPConstants.defaultPort))
                            parsed = try RouterPortConfig.parseAURPPeerSpec(peer, localPort: lp)
                        } else {
                            continue
                        }
                        drafts.append(RouterPortDraft(
                            kind: parsed.kind,
                            interface: parsed.interface,
                            seedMode: parsed.seedMode,
                            rangeStart: parsed.networkRange.map { "\($0.start)" } ?? "",
                            rangeEnd: parsed.networkRange.map { "\($0.end)" } ?? "",
                            zones: parsed.zones.joined(separator: ", ")
                        ))
                    }
                    if !drafts.isEmpty {
                        svc.ports = drafts
                        svc.selectedPortIndex = 0
                    }
                } else {
                    svc.ensureDefaultPorts(defaultInterface: appState.selectedInterfaceName)
                }
                svc.start()

            case "gui:macip":
                let svc = appState.macIPGatewayService
                if hasConfig {
                    if let name = cfg["gateway_name"]?.stringValue, !name.isEmpty { svc.gatewayName = name }
                    if let sub = cfg["subnet"]?.stringValue, !sub.isEmpty { svc.subnetCIDR = sub }
                    if let dns = cfg["dns_server"]?.stringValue, !dns.isEmpty { svc.dnsServer = dns }
                    if let iface = cfg["interface"]?.stringValue, !iface.isEmpty { svc.selectedInterface = iface }
                }
                let iface = svc.selectedInterface.isEmpty ? appState.selectedInterfaceName : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )

            case "gui:packet_monitor":
                let iface = cfg["interface"]?.stringValue
                    ?? cfg["transport"]?.objectValue?["interface"]?.stringValue
                    ?? (appState.selectedInterfaceName.isEmpty ? appState.availableInterfaces.first : appState.selectedInterfaceName)
                    ?? NetworkInterfaces.defaultEthernetInterface()
                let useXPC = appState.shouldUseHelper(forInterface: iface)
                appState.packetMonitor.start(transport: .etherTalk(interface: iface, useXPC: useXPC))

            default:
                break
            }
        }

        // Wait briefly for asynchronous service startup to complete or surface an error
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let state = await MainActor.run { () -> (starting: Bool, running: Bool, error: String) in
                switch guiID {
                case "gui:file_sharing":
                    let s = appState.fileSharingService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:retro_proxy":
                    let s = appState.retroProxyService
                    let err = !s.httpErrorMessage.isEmpty ? s.httpErrorMessage : s.tlsErrorMessage
                    return (s.isHTTPStarting || s.isTLSStarting, s.isAnyRunning, err)
                case "gui:print_sharing":
                    let s = appState.printSharingService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:time_server":
                    let s = appState.timeServerService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:arap":
                    let s = appState.arapService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:netboot":
                    let s = appState.netBootService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:router":
                    let s = appState.routerService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:macip":
                    let s = appState.macIPGatewayService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:packet_monitor":
                    let s = appState.packetMonitor
                    return (false, s.isCapturing, s.errorMessage)
                default:
                    return (false, false, "")
                }
            }
            if !state.starting {
                if !state.running && !state.error.isEmpty {
                    throw AfterTalkMCPError.operationFailed(state.error)
                }
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let effectiveID = registerAlias(serviceID, for: guiID)
        await eventBus.notifyResourceUpdated(
            "aftertalk://services",
            "aftertalk://services/\(effectiveID)/snapshot",
            "aftertalk://gui/state/services"
        )
        return try await serviceStatus(serviceID: effectiveID)
    }

    func stopService(serviceID: String, graceSeconds: Int?) async throws -> Value {
        if let guiID = resolveGUIServiceID(serviceID), let appState {
            let handled: Bool
            switch guiID {
            case "gui:file_sharing":
                await appState.fileSharingService.stopAndWait(graceSeconds: graceSeconds)
                handled = true
            case "gui:retro_proxy":
                await appState.retroProxyService.stopAllAndWait()
                handled = true
            default:
                handled = await MainActor.run { () -> Bool in
                    switch guiID {
                    case "gui:print_sharing": appState.printSharingService.stop(); return true
                    case "gui:router": appState.routerService.stop(); return true
                    case "gui:macip": appState.macIPGatewayService.stop(); return true
                    case "gui:time_server": appState.timeServerService.stop(); return true
                    case "gui:netboot": appState.netBootService.stop(); return true
                    case "gui:arap": appState.arapService.stop(); return true
                    case "gui:packet_monitor": appState.packetMonitor.stop(); return true
                    default: return false
                    }
                }
            }
            if handled {
                clearAliases(for: guiID)
                await eventBus.notifyResourceUpdated("aftertalk://services", "aftertalk://gui/state/services")
                return .object([
                    "service_id": .string(serviceID),
                    "gui_service_id": .string(guiID),
                    "managed_by": .string("gui"),
                    "stopped": .bool(true),
                ])
            }
        }
        return try await standalone.stopService(serviceID: serviceID, graceSeconds: graceSeconds)
    }

    func serviceStatus(serviceID: String) async throws -> Value {
        if let guiID = resolveGUIServiceID(serviceID) {
            if let val = await MainActor.run(body: { [weak appState] () -> Value? in
                guard let appState else { return nil }
                switch guiID {
                case "gui:file_sharing":
                    let s = appState.fileSharingService
                    let sessions: [Value] = s.connectedSessions.map { sess in
                        .object([
                            "id": .int(Int(sess.id)),
                            "client": .string(sess.clientDescription),
                            "user": .string(sess.userName),
                            "is_guest": .bool(sess.isGuest),
                            "open_forks": .int(sess.openForks),
                            "open_volumes": .array(sess.openVolumes.map { .string($0) }),
                        ])
                    }
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("afp_server"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "server_name": .string(s.serverName),
                        "bound_address": .string(s.boundAddress),
                        "bound_tcp_address": .string(s.boundTCPAddress),
                        "tcp_port": .int(Int(s.boundTCPPort)),
                        "allow_guest": .bool(s.allowGuest),
                        "auth_user": s.authUsername.isEmpty ? .null : .string(s.authUsername),
                        "allow_change_password": .bool(s.allowChangePassword && !s.authUsername.isEmpty),
                        "volumes": .array(s.volumes.map { .string($0.name) }),
                        "active_sessions": .array(sessions),
                    ])
                case "gui:print_sharing":
                    let s = appState.printSharingService
                    let jobs: [Value] = s.receivedJobs.map { j in
                        .object([
                            "title": .string(j.title),
                            "source": .string(j.fromAddress),
                            "bytes": .int(j.byteCount),
                            "transport": .string(j.transport.rawValue),
                            "format": .string(j.format),
                            "detail": .string(j.detail),
                        ])
                    }
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("print_server"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "printer_name": .string(s.printerName),
                        "bound_address": .string(s.boundAddress),
                        "bound_lpr_address": .string(s.boundLPRAddress),
                        "lpr_port": s.boundLPRPort > 0 ? .int(Int(s.boundLPRPort)) : .null,
                        "active_printers": .string(s.activePrinterSummary),
                        "received_jobs": .int(s.receivedJobs.count),
                        "recent_jobs": .array(jobs),
                    ])
                case "gui:router":
                    let snap = appState.routerService.snapshot
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("router"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(appState.routerService.isRunning),
                        "ports_count": .int(snap.ports.count),
                        "routes_count": .int(snap.routes.count),
                        "zones": .array(snap.zones.map { .string($0.zoneName) }),
                    ])
                case "gui:macip":
                    let s = appState.macIPGatewayService
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("macip"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "gateway_name": .string(s.gatewayName),
                        "bound_address": .string(s.boundAddress),
                        "subnet": .string(s.subnetCIDR),
                        "leases_count": .int(s.leases.count),
                    ])
                case "gui:time_server":
                    let s = appState.timeServerService
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("time_server"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "timelord": .object([
                            "is_running": .bool(s.timeLordRunning),
                            "address": .string(s.timeLordAddress),
                            "requests_served": .int(Int(s.timeLordRequests)),
                        ]),
                        "sntp": .object([
                            "is_running": .bool(s.sntpRunning),
                            "port": .int(Int(s.sntpBoundPort ?? 0)),
                            "requests_served": .int(Int(s.sntpRequests)),
                        ]),
                    ])
                case "gui:netboot":
                    let s = appState.netBootService
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("netboot"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "images_count": .int(s.discoveredImages.count),
                        "tftp_port": s.boundTFTPPort.map { .int(Int($0)) } ?? .null,
                        "bsdp_port": s.boundBSDPPort.map { .int(Int($0)) } ?? .null,
                        "afp_port": s.boundAFPPort.map { .int(Int($0)) } ?? .null,
                        "tftp_transfers": .int(Int(s.tftpTransfersCompleted)),
                        "bsdp_list_count": .int(Int(s.bsdpListCount)),
                        "bsdp_select_count": .int(Int(s.bsdpSelectCount)),
                    ])
                case "gui:retro_proxy":
                    let s = appState.retroProxyService
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("retro_proxy"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isAnyRunning),
                        "http_running": .bool(s.isHTTPRunning),
                        "http_port": .int(Int(s.httpBoundPort)),
                        "bind_host": .string(s.httpBindHost),
                        "mode": .string(s.currentTransformMode.rawValue),
                        "total_requests": .int(Int(s.httpTotalRequests)),
                        "active_connections": .int(s.httpActiveConnections),
                        "tls_running": .bool(s.isTLSRunning),
                        "tls_active_listeners": .int(s.tlsActiveListeners),
                        "log_count": .int(s.logEntries.count),
                    ])
                case "gui:arap":
                    let s = appState.arapService
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("arap"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "zone": .string(s.snapshot.zone),
                        "network": .int(Int(s.snapshot.network)),
                        "tcp_port": s.snapshot.tcpBoundPort.map { .int(Int($0)) } ?? .null,
                        "serial_active": .bool(s.snapshot.serialActive),
                        "active_clients": .int(s.snapshot.clients.count),
                        "total_sessions_served": .int(Int(s.snapshot.totalSessionsServed)),
                    ])
                case "gui:packet_monitor":
                    let pm = appState.packetMonitor
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("packet_monitor"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(pm.isCapturing),
                        "interface": .string(pm.activeInterface),
                        "buffered_count": .int(pm.packets.count),
                        "total_captured": .int(Int(pm.totalCapturedCount)),
                    ])
                default: return nil
                }
            }) {
                return val
            }
        }
        return try await standalone.serviceStatus(serviceID: serviceID)
    }

    func serviceAction(serviceID: String, action: String, params: [String: Value]?) async throws -> Value {
        if let guiID = resolveGUIServiceID(serviceID), let appState {
            let lowerAction = action.lowercased()
            switch (guiID, lowerAction) {
            case ("gui:packet_monitor", "clear"):
                await MainActor.run { appState.packetMonitor.clear() }
                return .object(["service_id": .string(serviceID), "action": .string("clear"), "ok": .bool(true)])
            case ("gui:packet_monitor", "select_packet"):
                guard let pid = params?["packet_id"]?.intValue else {
                    throw AfterTalkMCPError.invalidArgument("'packet_id' is required.")
                }
                await MainActor.run { appState.packetMonitor.selectedPacketID = UInt64(max(0, pid)) }
                return .object(["service_id": .string(serviceID), "selected_packet_id": .int(pid)])
            case ("gui:file_sharing", "broadcast_message"):
                guard let msg = params?["message"]?.stringValue, !msg.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'message' is required.")
                }
                let delivered = await appState.fileSharingService.broadcastMessage(msg)
                return .object(["service_id": .string(serviceID), "broadcast": .string(msg), "delivered": .int(delivered), "ok": .bool(true)])
            case ("gui:file_sharing", "disconnect_peer"):
                guard let pid = params?["peer_id"]?.stringValue, !pid.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'peer_id' is required.")
                }
                await appState.fileSharingService.disconnectPeer(peerID: pid)
                return .object(["service_id": .string(serviceID), "disconnected_peer": .string(pid), "ok": .bool(true)])
            case ("gui:print_sharing", "list_jobs"):
                let jobs = await MainActor.run {
                    appState.printSharingService.receivedJobs.map { j in
                        Value.object([
                            "title": .string(j.title),
                            "source": .string(j.fromAddress),
                            "bytes": .int(j.byteCount),
                            "transport": .string(j.transport.rawValue),
                            "format": .string(j.format),
                            "detail": .string(j.detail),
                        ])
                    }
                }
                return .object(["service_id": .string(serviceID), "jobs": .array(jobs)])
            case ("gui:retro_proxy", "clear_log"):
                await MainActor.run { appState.retroProxyService.clearLog() }
                return .object(["service_id": .string(serviceID), "action": .string("clear_log"), "ok": .bool(true)])
            default:
                throw AfterTalkMCPError.invalidArgument("Unsupported action '\(action)' for GUI service '\(guiID)'.")
            }
        }
        return try await standalone.serviceAction(serviceID: serviceID, action: action, params: params)
    }

    // MARK: - P2P, Mounts & Program Linking

    func p2pStatus(includeDirectory: Bool, query: String?, accessFilter: String?) async throws -> Value {
        try await standalone.p2pStatus(includeDirectory: includeDirectory, query: query, accessFilter: accessFilter)
    }

    func p2pConfigure(params: [String: Value]) async throws -> Value {
        try await standalone.p2pConfigure(params: params)
    }

    func p2pPeerAction(action: String, peerID: String?, greeting: String?, expiresHours: Double?, permissions: [String: Value]?, shareOverrides: [String: String]?) async throws -> Value {
        try await standalone.p2pPeerAction(action: action, peerID: peerID, greeting: greeting, expiresHours: expiresHours, permissions: permissions, shareOverrides: shareOverrides)
    }

    func listMounts() async -> Value {
        let guiMounts = await MainActor.run { [weak appState] () -> Value? in
            guard let appState else { return nil }
            let fs = appState.fskitService
            return .object([
                "platform": .string(appState.mountUIPlatform == .linux ? "linux" : "macos"),
                "extension_status": .string(fs.extensionStatus.label),
                "helper_status": .string(fs.helperStatus.label),
                "mounted_volumes": .array(fs.mountedVolumes.map { v in
                    .object([
                        "id": .string(v.id),
                        "name": .string(v.name),
                        "source_url": .string(v.sourceURL),
                        "mount_point": .string(v.mountPoint.path),
                        "read_only": .bool(v.isReadOnly),
                    ])
                }),
            ])
        }
        if let guiMounts { return guiMounts }
        return await standalone.listMounts()
    }

    func mountVolume(mountPoint: String, savedServer: String?, transport: TransportSpec?, credentials: CredentialRef?, volume: String?, readOnly: Bool) async throws -> Value {
        try await standalone.mountVolume(mountPoint: mountPoint, savedServer: savedServer, transport: transport, credentials: credentials, volume: volume, readOnly: readOnly)
    }

    func unmountVolume(mountPoint: String) async throws -> Value {
        try await standalone.unmountVolume(mountPoint: mountPoint)
    }

    func ppcListPorts(target: String, transport: TransportSpec?, credentials: CredentialRef?) async throws -> Value {
        try await standalone.ppcListPorts(target: target, transport: transport, credentials: credentials)
    }

    func ppcGetDictionary(target: String, portName: String, transport: TransportSpec?, credentials: CredentialRef?) async throws -> Value {
        try await standalone.ppcGetDictionary(target: target, portName: portName, transport: transport, credentials: credentials)
    }

    func ppcSendEvent(target: String, portName: String, eventClass: String, eventID: String, parameters: [String: Value]?, waitReply: Bool, transport: TransportSpec?, credentials: CredentialRef?) async throws -> Value {
        try await standalone.ppcSendEvent(target: target, portName: portName, eventClass: eventClass, eventID: eventID, parameters: parameters, waitReply: waitReply, transport: transport, credentials: credentials)
    }

    func anaDiscover(transport: TransportSpec?, host: String?, port: UInt16?, zone: String?, timeoutSeconds: Double) async throws -> Value {
        try await standalone.anaDiscover(transport: transport, host: host, port: port, zone: zone, timeoutSeconds: timeoutSeconds)
    }

    func anaCommand(target: String?, action: String, anaSessionID: String?, params: [String: Value]?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value {
        try await standalone.anaCommand(target: target, action: action, anaSessionID: anaSessionID, params: params, transport: transport, credentials: credentials, timeoutSeconds: timeoutSeconds)
    }

    func anaScreenshot(target: String?, anaSessionID: String?, controlMode: Bool, keepSession: Bool, refresh: Bool, useTileProtocol: Bool?, timeoutSeconds: Double, maxWidth: Int?, maxHeight: Int?, transport: TransportSpec?, credentials: CredentialRef?) async throws -> (payload: Value, pngData: Data) {
        try await standalone.anaScreenshot(target: target, anaSessionID: anaSessionID, controlMode: controlMode, keepSession: keepSession, refresh: refresh, useTileProtocol: useTileProtocol, timeoutSeconds: timeoutSeconds, maxWidth: maxWidth, maxHeight: maxHeight, transport: transport, credentials: credentials)
    }

    func anaInput(target: String?, anaSessionID: String?, action: String, x: Int?, y: Int?, toX: Int?, toY: Int?, steps: Int?, key: String?, text: String?, modifiers: [String]?, captureScreenshot: Bool, settleMilliseconds: Int?, keepSession: Bool, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> (payload: Value, pngData: Data?) {
        try await standalone.anaInput(target: target, anaSessionID: anaSessionID, action: action, x: x, y: y, toX: toX, toY: toY, steps: steps, key: key, text: text, modifiers: modifiers, captureScreenshot: captureScreenshot, settleMilliseconds: settleMilliseconds, keepSession: keepSession, transport: transport, credentials: credentials, timeoutSeconds: timeoutSeconds)
    }

    // MARK: - Generic Live GUI State (`MCPInspectable`), Dispatch & Screenshot

    func guiGetState(path: String?) async throws -> Value {
        let root = await MainActor.run { [weak appState] () -> Value in
            guard let appState else { return .object(["gui_attached": .bool(false)]) }
            return appState.buildMCPStateTree()
        }
        guard let sliced = MCPValueCodec.slice(root, path: path) else {
            throw AfterTalkMCPError.invalidArgument("GUI state path '\(path ?? "")' not found.")
        }
        return sliced
    }

    func guiDispatch(action: String, params: [String: Value]?) async throws -> Value {
        let p = params ?? [:]
        return try await MainActor.run { [weak appState] () -> Value in
            guard let appState else {
                throw AfterTalkMCPError.guiNotAttached
            }
            return try appState.dispatchMCPGUIAction(action: action, params: p)
        }
    }

    func guiScreenshot(windowID: String?) async throws -> (payload: Value, pngData: Data) {
        if let windowID, !windowID.isEmpty {
            await MainActor.run { [weak appState] in
                appState?.focusWindowByMCPName(windowID)
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-mcp-shot-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let focusedOnly = (windowID != nil && !windowID!.isEmpty)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Task { @MainActor in
                Application.requestSnapshot(to: tempURL, focusedOnly: focusedOnly) {
                    cont.resume()
                }
            }
        }
        guard let data = try? Data(contentsOf: tempURL), !data.isEmpty else {
            throw AfterTalkMCPError.operationFailed("Could not capture GUI screenshot.")
        }
        return (
            .object([
                "window_id": windowID.map { .string($0) } ?? .string("all"),
                "bytes": .int(data.count),
                "mime_type": .string("image/png"),
            ]),
            data
        )
    }
}
