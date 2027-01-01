// GUIMCPBackend.swift
// AfterTalkGUI
//
// The MCP calls whose answer depends on the running app: its Finder windows, mounts and peers here,
// its packet monitor, services and windows in the extensions.

import AfterTalkDaemon
import Foundation
import MCP
import AfterTalkMCP
import Shared
import AppleTalkP2P
import AfterTalkClient

/// Answers the MCP calls that depend on the running app. All others go to ``standalone``.
final class GUIMCPBackend: AfterTalkMCPBackend, @unchecked Sendable {
    typealias Value = MCP.Value
    let standalone: StandaloneMCPBackend
    var eventBus: MCPEventBus { standalone.eventBus }

    weak var appState: AppState?
    private let aliasLock = NSLock()
    private var guiServiceAliases: [String: String] = [:]

    init(appState: AppState, configuration: MCPConfiguration) {
        self.appState = appState
        self.standalone = StandaloneMCPBackend(
            configuration: configuration,
            appPeerManager: { [weak appState] in await appState?.p2pService.manager }
        )
    }

    func resolveGUIServiceID(_ serviceID: String) -> String? {
        if serviceID.hasPrefix("gui:") { return serviceID }
        return aliasLock.withLock { guiServiceAliases[serviceID] }
    }

    func registerAlias(_ customID: String?, for canonicalGUIID: String) -> String {
        guard let customID, !customID.isEmpty, customID != canonicalGUIID else {
            return canonicalGUIID
        }
        aliasLock.withLock { guiServiceAliases[customID] = canonicalGUIID }
        return customID
    }

    func clearAliases(for canonicalGUIID: String) {
        aliasLock.withLock {
            guiServiceAliases = guiServiceAliases.filter { $0.value != canonicalGUIID }
        }
    }

    func shutdown() async {
        await standalone.shutdown()
    }

    // MARK: - Capabilities

    func capabilitiesSnapshot() async -> Value {
        let base = await standalone.capabilitiesSnapshot()
        guard case .object(var dict) = base else { return base }
        dict["gui_attached"] = .bool(true)
        dict["mode"] = .string(MCPRuntimeMode.guiAttached.rawValue)
        return .object(dict)
    }

    // MARK: - AFP Sessions

    func sessionsSnapshot() async -> Value {
        let base = await standalone.sessionsSnapshot()
        let guiWindows = await MainActor.run { [weak appState] () -> [Value] in
            guard let appState else { return [] }
            return appState.browserSessions.filter(\.isOpen).map { s in
                .object([
                    "window_id": .string(s.id.uuidString),
                    "server_name": .string(s.serverName),
                    "volume": .string(s.volumeName),
                    "path": .string(AFPPath(components: s.pathComponents, isAbsolute: true).string),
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

    func connectAFP(
        savedServer: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        volume: String?,
        readOnly: Bool?,
        openInGUI: Bool,
        uam: String?
    ) async throws -> Value {
        let base = try await standalone.connectAFP(
            savedServer: savedServer,
            transport: transport,
            credentials: credentials,
            volume: volume,
            readOnly: readOnly,
            openInGUI: openInGUI,
            uam: uam
        )
        guard openInGUI, let appState else { return base }
        let openedGUI = await MainActor.run { () -> Bool in
            if let name = savedServer, !name.isEmpty,
               let saved = appState.savedServerStore.servers.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.key == name }) {
                appState.connectSavedServer(saved)
                return true
            }
            if let host = transport?.host, !host.isEmpty,
               let saved = appState.savedServerStore.servers.first(where: { $0.host.caseInsensitiveCompare(host) == .orderedSame }) {
                appState.connectSavedServer(saved)
                return true
            }
            return false
        }
        guard case .object(var dict) = base else { return base }
        dict["opened_in_gui"] = .bool(openedGUI)
        return .object(dict)
    }

    // MARK: - Live P2P Trusted Peers Wiring (`appState.p2pService` + Standalone Fallback)

    func p2pStatus(includeDirectory: Bool, query: String?, accessFilter: String?) async throws -> Value {
        let mgr = await MainActor.run { [weak appState] () -> P2PManager? in
            appState?.p2pService.manager
        }
        guard let mgr else {
            return try await standalone.p2pStatus(includeDirectory: includeDirectory, query: query, accessFilter: accessFilter)
        }
        let cfg = await mgr.currentConfig()
        let snap = await mgr.snapshot()
        return StandaloneMCPBackend.encodeP2PSnapshot(
            snap,
            config: cfg,
            includeDirectory: includeDirectory,
            query: query,
            accessFilter: accessFilter
        )
    }

    func p2pConfigure(params: [String: Value]) async throws -> Value {
        let mgrAndState = await MainActor.run { [weak appState] () -> (P2PManager, AppState)? in
            guard let appState, let mgr = appState.p2pService.manager else { return nil }
            return (mgr, appState)
        }
        guard let (mgr, appState) = mgrAndState else {
            return try await standalone.p2pConfigure(params: params)
        }

        var turnServer = await mgr.currentConfig().turnServer
        try turnServer.update(
            server: params["turn_server"]?.stringValue,
            username: params["turn_username"]?.stringValue,
            password: params["turn_password"]?.stringValue,
            relayOnly: params["relay_only"]?.boolValue
        )
        let newTURNServer = turnServer
        let requestedEnabled = params["enabled"]?.boolValue
        let requestedAutoBridge = params["auto_lan_bridge"]?.boolValue
        let requestedAutoBridgeIfaces = params["auto_lan_bridge_interfaces"]?.arrayValue?.compactMap(\.stringValue)
        let requestedVisibility = try PeerVisibility.setting(params["visibility"]?.stringValue, named: "visibility")
        let requestedPrivacy = try RequestPrivacyPolicy.setting(params["privacy_policy"]?.stringValue, named: "privacy_policy")

        // First, so that a node that goes offline does not announce its new settings before.
        if requestedEnabled == false, await mgr.snapshot().isRunning {
            await MainActor.run { appState.p2pService.stop() }
            await mgr.stop()
        }

        await MainActor.run {
            let p2p = appState.p2pService
            if let name = params["display_name"]?.stringValue { p2p.displayName = name }
            if let zone = params["zone"]?.stringValue { p2p.zoneName = zone }
            if let note = params["note"]?.stringValue { p2p.note = note }
            if let relays = params["relays"]?.arrayValue?.compactMap(\.stringValue), !relays.isEmpty {
                p2p.relaysText = relays.joined(separator: "\n")
            }
            p2p.turnHost = newTURNServer.host
            p2p.turnPort = "\(newTURNServer.port)"
            p2p.turnUsername = newTURNServer.username
            p2p.turnPassword = newTURNServer.password
            p2p.turnRelayOnly = newTURNServer.relayOnly
            if let autoBridge = requestedAutoBridge { p2p.autoLANBridgeEnabled = autoBridge }
            if let lobby = params["lobby"]?.boolValue { p2p.lobbyEnabled = lobby }
            if let anyone = params["lobby_messages_from_anyone"]?.boolValue { p2p.lobbyMessagesFromAnyone = anyone }
            if let vis = requestedVisibility, let idx = PeerVisibility.allCases.firstIndex(of: vis) {
                p2p.visibilityIndex = Int32(idx)
            }
            if let policy = requestedPrivacy, let idx = RequestPrivacyPolicy.allCases.firstIndex(of: policy) {
                p2p.privacyPolicyIndex = Int32(idx)
            }
            if let enabled = requestedEnabled {
                p2p.isEnabled = enabled
            }
            p2p.persistPreferences()
        }

        await mgr.updateConfig(announce: requestedVisibility != nil) { cfg in
            if let vis = requestedVisibility { cfg.visibility = vis }
            if let name = params["display_name"]?.stringValue { cfg.displayName = name }
            if let zone = params["zone"]?.stringValue { cfg.zoneName = zone }
            if let note = params["note"]?.stringValue { cfg.note = note }
            if let relays = params["relays"]?.arrayValue?.compactMap(\.stringValue), !relays.isEmpty {
                cfg.relays = relays
            }
            cfg.turnServer = newTURNServer
            if let autoBridge = requestedAutoBridge { cfg.autoLANBridge.enabled = autoBridge }
            if let lobby = params["lobby"]?.boolValue { cfg.lobbyEnabled = lobby }
            if let anyone = params["lobby_messages_from_anyone"]?.boolValue { cfg.lobbyMessagesFromAnyone = anyone }
            if let bridgeIfaces = requestedAutoBridgeIfaces {
                cfg.autoLANBridge.interfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(bridgeIfaces)
            }
            if let policy = requestedPrivacy { cfg.privacyPolicy = policy }
        }
        if requestedEnabled == true, await !mgr.snapshot().isRunning {
            await MainActor.run { appState.p2pService.start() }
            await mgr.start()
        }

        let updatedSnap = await mgr.snapshot()
        await MainActor.run {
            appState.p2pService.snapshot = updatedSnap
        }
        await eventBus.notifyResourceUpdated("aftertalk://p2p/state", "aftertalk://gui/state/p2p")
        return try await p2pStatus(includeDirectory: false, query: nil, accessFilter: nil)
    }

    func p2pLobby(action: String, params: [String: Value]) async throws -> Value {
        let (manager, nickname) = await MainActor.run { [weak appState] in
            (appState?.p2pService.manager, appState?.chatRoomService.nickname ?? "")
        }
        guard let manager else { return try await standalone.p2pLobby(action: action, params: params) }
        return try await StandaloneMCPBackend.performInLobby(
            action, params, of: manager, nickname: ChatRoomService.isUsable(nickname: nickname) ? nickname : nil
        )
    }

    func p2pPeerAction(
        action: String,
        peerID: String?,
        greeting: String?,
        expiresHours: Double?,
        permissions: [String: Value]?,
        shareOverrides: [String: String]?
    ) async throws -> Value {
        let mgr = await MainActor.run { [weak appState] () -> P2PManager? in
            appState?.p2pService.manager
        }
        guard let mgr else {
            return try await standalone.p2pPeerAction(
                action: action,
                peerID: peerID,
                greeting: greeting,
                expiresHours: expiresHours,
                permissions: permissions,
                shareOverrides: shareOverrides
            )
        }
        let result = try await StandaloneMCPBackend.executeP2PPeerAction(
            on: mgr,
            action: action,
            peerID: peerID,
            greeting: greeting,
            expiresHours: expiresHours,
            permissions: permissions,
            shareOverrides: shareOverrides
        )
        let updatedSnap = await mgr.snapshot()
        await MainActor.run { [weak appState] in
            appState?.p2pService.snapshot = updatedSnap
        }
        await eventBus.notifyResourceUpdated("aftertalk://p2p/state", "aftertalk://gui/state/p2p")
        return result
    }

    // MARK: - Mounts

    func listMounts() async -> Value {
        // `mount_volume` and `unmount_volume` do not go through the app's own mount service.
        await appState?.fskitService.scanMounts()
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

}
