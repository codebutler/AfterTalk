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
import AfterTalkMCP
import AFPProtocol
import AppleTalkCore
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

    private let approvalStore: MCPApprovalStore
    private var unixListener: UnixSocketListener?
    private var httpServer: LocalMCPHTTPServer?
    private var guiBackend: GUIMCPBackend?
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

    func start(appState: AppState) {
        boundAppState = appState
        errorMessage = ""
        let path = MCPConfiguration.defaultSocketPath()
        socketPath = path
        let desiredHTTP = enableLocalHTTP
        let desiredPort = Int(httpPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? LocalMCPHTTPServer.defaultPort
        let ro = readOnly

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.stopInternal()

            await self.approvalStore.setOnChange { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.applyApprovalSnapshot(snapshot)
                }
            }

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
            self.guiBackend = backend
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
                self.unixListener = listener
                self.isListening = true
            } catch {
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
                    self.httpServer = http
                    self.boundHTTPPort = await http.boundPort
                    self.isHTTPListening = true
                } catch {
                    self.errorMessage = "Unix socket active, but HTTP failed on port \(desiredPort): \(error.localizedDescription)"
                }
            }

            self.updateStatusLine()
            await self.refreshApprovalSnapshot()
        }
    }

    func stop() {
        Task { @MainActor [weak self] in
            await self?.stopInternal()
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
        guard isListening, let appState = boundAppState else { return }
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
                body: "\(item.displayName) wants to connect via \(item.transportDescription). Open MCP Activity to approve."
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
        let snippet = """
        {
          "mcpServers": {
            "aftertalk": {
              "command": "aft",
              "args": ["mcp"]
            }
          }
        }
        """
        PlatformBridge.copyToClipboard(snippet)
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
            selectedApprovedIndex = 0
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

    init(appState: AppState, configuration: MCPConfiguration) {
        self.appState = appState
        self.configuration = configuration
        let bus = MCPEventBus()
        self.eventBus = bus
        self.standalone = StandaloneMCPBackend(configuration: configuration, eventBus: bus)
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

    func transferFile(source: FileTarget, destination: FileTarget, preserveMetadata: Bool, createParents: Bool, clearHasBeenInited: Bool) async throws -> Value {
        try await standalone.transferFile(source: source, destination: destination, preserveMetadata: preserveMetadata, createParents: createParents, clearHasBeenInited: clearHasBeenInited)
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

    // MARK: - Managed Services (Standalone + GUI Live Services)

    func listServices(kind: String?) async -> Value {
        let base = await standalone.listServices(kind: kind)
        let guiServices = await MainActor.run { [weak appState] () -> [Value] in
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
            return all.filter { kind == nil || kind!.isEmpty || $0.kind == kind!.lowercased() }.map { svc in
                .object(["service_id": .string(svc.id), "kind": .string(svc.kind), "managed_by": .string("gui"), "is_running": .bool(svc.running)])
            }
        }
        guard case .object(var dict) = base else { return base }
        dict["gui_services"] = .array(guiServices)
        return .object(dict)
    }

    func startService(kind: String, config: [String: Value]?, serviceID: String?) async throws -> Value {
        try await standalone.startService(kind: kind, config: config, serviceID: serviceID)
    }

    func stopService(serviceID: String, graceSeconds: Int?) async throws -> Value {
        if serviceID.hasPrefix("gui:") {
            let handled = await MainActor.run { [weak appState] () -> Bool in
                guard let appState else { return false }
                switch serviceID {
                case "gui:file_sharing": appState.fileSharingService.stop(); return true
                case "gui:print_sharing": appState.printSharingService.stop(); return true
                case "gui:router": appState.routerService.stop(); return true
                case "gui:macip": appState.macIPGatewayService.stop(); return true
                case "gui:time_server": appState.timeServerService.stop(); return true
                case "gui:netboot": appState.netBootService.stop(); return true
                case "gui:retro_proxy": appState.retroProxyService.stopAll(); return true
                case "gui:arap": appState.arapService.stop(); return true
                case "gui:packet_monitor": appState.packetMonitor.stop(); return true
                default: return false
                }
            }
            if handled {
                return .object(["service_id": .string(serviceID), "stopped": .bool(true)])
            }
        }
        return try await standalone.stopService(serviceID: serviceID, graceSeconds: graceSeconds)
    }

    func serviceStatus(serviceID: String) async throws -> Value {
        if serviceID.hasPrefix("gui:") {
            if let val = await MainActor.run(body: { [weak appState] () -> Value? in
                guard let appState else { return nil }
                switch serviceID {
                case "gui:file_sharing":
                    return .object(["service_id": .string(serviceID), "kind": .string("afp_server"), "is_running": .bool(appState.fileSharingService.isRunning), "server_name": .string(appState.fileSharingService.serverName), "volumes": .int(appState.fileSharingService.volumes.count)])
                case "gui:print_sharing":
                    return .object(["service_id": .string(serviceID), "kind": .string("print_server"), "is_running": .bool(appState.printSharingService.isRunning), "received_jobs": .int(appState.printSharingService.receivedJobs.count)])
                case "gui:router":
                    return .object(["service_id": .string(serviceID), "kind": .string("router"), "is_running": .bool(appState.routerService.isRunning)])
                case "gui:macip":
                    return .object(["service_id": .string(serviceID), "kind": .string("macip"), "is_running": .bool(appState.macIPGatewayService.isRunning)])
                case "gui:time_server":
                    return .object(["service_id": .string(serviceID), "kind": .string("time_server"), "is_running": .bool(appState.timeServerService.isRunning)])
                case "gui:netboot":
                    return .object(["service_id": .string(serviceID), "kind": .string("netboot"), "is_running": .bool(appState.netBootService.isRunning)])
                case "gui:retro_proxy":
                    return .object(["service_id": .string(serviceID), "kind": .string("retro_proxy"), "is_running": .bool(appState.retroProxyService.isAnyRunning)])
                case "gui:arap":
                    return .object(["service_id": .string(serviceID), "kind": .string("arap"), "is_running": .bool(appState.arapService.isRunning), "active_clients": .int(appState.arapService.snapshot.clients.count)])
                case "gui:packet_monitor":
                    return .object(["service_id": .string(serviceID), "kind": .string("packet_monitor"), "is_running": .bool(appState.packetMonitor.isCapturing), "buffered_count": .int(appState.packetMonitor.packets.count)])
                default: return nil
                }
            }) {
                return val
            }
        }
        return try await standalone.serviceStatus(serviceID: serviceID)
    }

    func serviceAction(serviceID: String, action: String, params: [String: Value]?) async throws -> Value {
        if serviceID == "gui:packet_monitor" {
            if action.lowercased() == "clear" {
                await MainActor.run { [weak appState] in appState?.packetMonitor.clear() }
                return .object(["service_id": .string(serviceID), "action": .string("clear"), "ok": .bool(true)])
            }
            if action.lowercased() == "select_packet", let pid = params?["packet_id"]?.intValue {
                await MainActor.run { [weak appState] in appState?.packetMonitor.selectedPacketID = UInt64(max(0, pid)) }
                return .object(["service_id": .string(serviceID), "selected_packet_id": .int(pid)])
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
