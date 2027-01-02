// GUIActions.swift
// AfterTalkGUI
//
// Carries out the actions of the MCP tool `gui_dispatch`.

import AFPProtocol
import AfterTalkClient
import AfterTalkMCP
import Utilities
import ClassicMacArchives
import Foundation
import MCP
import Shared
import SwiftImGui

private typealias Value = MCP.Value

/// Windows whose selection Quick Look can show.
@MainActor
private protocol QuickLookWindow: AnyObject {
    var quickLook: QuickLookController { get }
    var quickLookOrderedItems: [AFPFileInfo] { get }
    var selectedNodeIDs: Set<UInt32> { get set }
    func openQuickLook(for item: AFPFileInfo, fullFile: Bool)
    func toggleQuickLook()
    func stepQuickLookSelection(delta: Int)
    func closeContentViewer()
}
extension BrowserSession: QuickLookWindow {}
extension DiskImageSession: QuickLookWindow {}

/// Carries out the actions of the MCP tool `gui_dispatch`.
@MainActor
struct GUIActions {
    let app: AppState
    private let action: String
    private let params: [String: Value]

    init(_ app: AppState, action: String = "", params: [String: MCP.Value] = [:]) {
        self.app = app
        self.action = action
        self.params = params
    }

    func run() throws -> MCP.Value {
        switch action.lowercased() {
        case "open_window", "focus_window", "window.open", "window.focus": try openWindow()
        case "close_window", "window.close": try closeWindow()
        case "refresh", "chooser.refresh", "browser.refresh": try refresh()
        case "navigate": try navigate()
        case "select": try select()
        case "quick_look", "browser.quick_look": try quickLook()
        case "set_view": try setView()
        case "chooser.connect_saved": try connectSaved()
        case "toggle_compact_mode", "window.zoom": zoom()
        case "set_main_view", "main_window.set_view": try setMainView()
        case "network_map.set_orientation": try setMapOrientation()
        case "network_map.select_node": try selectMapNode()
        case "network_map.set_open": try setMapNodeOpen()
        case "network_map.open_inspector": try openMapInspector()
        case "network_map.close_inspector": done { app.closeNetworkMapInspector() }
        case "network_map.refresh_inspector": done { app.refreshRemoteHostInspector() }
        case "network_map.set_host_icon": try setHostIcon()
        case "network_map.open_icon_picker": try openIconPicker()
        case "patch_settings", "settings.set": patchSettings()
        case "dismiss_alert", "alert.dismiss": done { app.dismissErrorAlert() }
        case "clipboard_pull": done { app.pullFocusedClipboard() }
        case "clipboard_push": done { app.pushFocusedClipboard() }
        case "clipboard_type": done { app.typeFocusedClipboard() }
        case "remote_send_key": try sendKey()
        case "remote_screenshot": try takeRemoteScreenshot()
        case "remote_record_start": try startRecording()
        case "remote_record_stop": try stopRecording()
        default: throw AfterTalkMCPError.invalidArgument("Unknown gui_dispatch action '\(action)'.")
        }
    }

    /// The first of these parameters that is given.
    private func param(_ names: String...) -> Value? {
        names.lazy.compactMap { params[$0] }.first
    }

    private func reply(_ values: KeyValuePairs<String, Value> = [:]) -> Value {
        var object: [String: Value] = ["action": .string(action), "ok": .bool(true)]
        for (key, value) in values { object[key] = value }
        return .object(object)
    }

    private func done(_ body: () -> Void) -> Value {
        body()
        return reply()
    }

    private func browser(for purpose: String) throws -> BrowserSession {
        guard let session = app.activeBrowserSession else {
            throw AfterTalkMCPError.invalidArgument("No open Finder browser window\(purpose).")
        }
        return session
    }

    // MARK: - Windows

    private func openWindow() throws -> Value {
        guard let name = param("window", "window_id", "name")?.stringValue, !name.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'params.window' is required for \(action).")
        }
        if name.lowercased() == "settings", let tab = params["tab"]?.intValue {
            app.openSettingsWindow(tab: Int32(clamping: tab))
        } else {
            try focusWindow(name)
        }
        return reply(["window": .string(name)])
    }

    /// The chat window with an ID of the state tree. `nil` if the ID is not one of a chat window.
    ///
    /// - Throws: If that window is not open, so that no other one is used in its place.
    private func chatWindow(_ id: String) throws -> ChatWindow? {
        guard id.lowercased().hasPrefix("chat_room:") else { return nil }
        let window = app.chatRoomService.windows.first {
            $0.isOpen && $0.id.uuidString.caseInsensitiveCompare(id.dropFirst("chat_room:".count)) == .orderedSame
        }
        guard let window else { throw AfterTalkMCPError.invalidArgument("The chat window '\(id)' is not open.") }
        return window
    }

    func focusWindow(_ name: String) throws {
        if let window = try chatWindow(name) { return app.chatRoomService.focus(window) }
        switch name.lowercased() {
        case "main", "main_window", "aftertalk": app.openMainWindow()
        case "network_map", "map": app.openNetworkMapWindow()
        case "toolbar": app.openMainWindow(compact: true)
        case "customize_toolbar": app.openCustomizeToolbarDialog()
        case "chooser": app.openChooserWindow()
        case "setup_wizard", "setup_assistant": app.openSetupWizard()
        case "about", "about_aftertalk": app.openAboutDialog()
        case "update", "software_update", "check_for_updates": app.openUpdateDialog()
        case "settings": app.openSettingsWindow()
        case "appleshare_activity": app.openAppleShareActivityWindow()
        case "backup_activity", "backups_activity": app.openBackupActivityWindow()
        case "backups", "backups_settings": app.openBackupsSettingsWindow()
        case "printers", "printing_activity": app.openPrintersWindow()
        case "laserwriter_utility", "printer_utility": app.openLaserWriterUtilityWindow()
        case "mounted_volumes": app.openMountedVolumesWindow()
        case "appletalk_tools", "network_inspector": app.openNetworkInspectorWindow()
        case "packet_monitor": app.openPacketMonitorWindow()
        case "appletalk_router", "router", "router_activity": app.openRouterActivityWindow()
        case "router_settings": app.openRouterSettingsWindow()
        case "program_linking", "ppc": app.openProgramLinkingWindow()
        case "script_editor", "applescript": app.openScriptEditorWindow()
        case "helper_monitor": app.openHelperMonitorWindow()
        case "p2p_activity", "peers_activity": app.openP2PActivityWindow()
        case "peers", "p2p", "p2p_settings", "peers_settings": app.openP2PSettingsWindow()
        case "retro_proxy_log", "proxy_activity": app.openRetroProxyLogWindow()
        case "time_activity": app.openTimeActivityWindow()
        case "chat_activity": app.openChatActivityWindow()
        case "chat_settings": app.openChatSettingsWindow()
        case "chat_room": app.chatRoomService.openOwnRoom()
        case "lobby": app.chatRoomService.openLobby()
        case "netboot_activity": app.openNetBootActivityWindow()
        case "arap_activity": app.openARAPActivityWindow()
        case "mcp_activity": app.openMCPActivityWindow()
        case "mcp_agent_instructions", "agent_instructions": app.openMCPAgentInstructions()
        case "remote_control", "network_assistant", "ana": app.openRemoteControlWindow()
        default:
            if let browser = browser(named: name) {
                SetWindowFocus.now("###browser_\(browser.id)")
            } else if name.caseInsensitiveCompare(GUIStateTree(app: app).focusedWindow) != .orderedSame {
                throw unknownWindow(name)
            }
        }
    }

    /// The open Finder window with this ID, as in `browsers` or `focused` of the state tree, or of this volume.
    private func browser(named name: String) -> BrowserSession? {
        let name = name.lowercased()
        let id = name.hasPrefix("browser:") ? String(name.dropFirst("browser:".count)) : name
        return app.browserSessions.first {
            $0.isOpen && ($0.id.uuidString.lowercased() == id || $0.volumeName.lowercased() == name)
        }
    }

    private func unknownWindow(_ name: String) -> AfterTalkMCPError {
        .invalidArgument("No open window is named '\(name)'. gui_get_state lists the windows.")
    }

    /// Close the named window, or the front window when there is no name.
    private func closeWindow() throws -> Value {
        let target = param("window", "window_id", "name")?.stringValue?.lowercased()
        if let target, let window = try chatWindow(target) {
            window.isOpen = false
            return reply()
        }
        switch target {
        case nil, GUIStateTree(app: app).focusedWindow.lowercased():
            app.closeCurrentWindow()
        case "main", "main_window", "aftertalk", "toolbar", "chooser", "network_map", "map",
             "remote_control", "network_assistant", "ana":
            app.discovery.stop()
            app.showMainWindow = false
        case "customize_toolbar": app.showCustomizeToolbar = false
        case "setup_wizard", "setup_assistant": app.setupWizard.skip(appState: app)
        case "about", "about_aftertalk": app.showAbout = false
        case "update", "software_update", "check_for_updates": app.showUpdateDialog = false
        case "settings", "router_settings", "peers", "p2p", "p2p_settings", "peers_settings", "chat_settings",
             "backups", "backups_settings":
            app.showSettings = false
        case "mcp_activity": app.showMCPActivity = false
        case "mcp_agent_instructions", "agent_instructions": app.closeMCPAgentInstructions()
        case "appleshare_activity": app.showAppleShareActivity = false
        case "backup_activity", "backups_activity": app.showBackupActivity = false
        case "printers", "printing_activity": app.showPrinters = false
        case "laserwriter_utility", "printer_utility":
            app.showLaserWriterUtility = false
            app.laserWriterUtility.stop()
        case "mounted_volumes": app.showMountedVolumes = false
        case "appletalk_tools", "network_inspector", "packet_monitor":
            app.showAppleTalkTools = false
            app.pingService.stop()
            app.networkInspector.stopAll()
            app.packetMonitor.stop()
        case "appletalk_router", "router", "router_activity": app.showRouterActivity = false
        case "program_linking", "ppc":
            app.showProgramLinking = false
            app.ppcService.stop()
        case "script_editor", "applescript":
            app.showScriptEditor = false
            app.scriptEditorService.stop()
        case "helper_monitor":
            app.showHelperMonitor = false
            app.helperMonitor.disconnect()
        case "p2p_activity", "peers_activity": app.showP2PActivity = false
        case "retro_proxy_log", "proxy_activity": app.showRetroProxyLog = false
        case "time_activity": app.showTimeActivity = false
        case "chat_activity": app.showChatActivity = false
        case "chat_room": app.chatRoomService.windows.first(where: \.isOwn)?.isOpen = false
        case "lobby": app.chatRoomService.windows.first(where: \.isLobby)?.isOpen = false
        case "netboot_activity": app.showNetBootActivity = false
        case "arap_activity": app.showARAPActivity = false
        case "network_map_inspector": app.closeNetworkMapInspector()
        case let name?:
            if let browser = browser(named: name) {
                app.requestClose([browser])
            } else if let image = app.diskImageSessions.first(where: {
                $0.isOpen && [$0.id.uuidString.lowercased(), "disk_image:\($0.id.uuidString.lowercased())"].contains(name)
            }) {
                image.isOpen = false
            } else {
                throw unknownWindow(name)
            }
        }
        return reply()
    }

    private func zoom() -> Value {
        if let compact = params["compact"]?.boolValue {
            app.setMainWindowCompact(compact)
        } else {
            app.toggleMainWindowCompactMode()
        }
        return reply(["compact_mode": .bool(app.isMainWindowCompact)])
    }

    private func setMainView() throws -> Value {
        let name = param("view", "mode")?.stringValue?.lowercased() ?? "map"
        guard let mode = MainWindowViewMode(rawValue: name) else {
            throw AfterTalkMCPError.invalidArgument("Invalid main window view '\(name)'. Expected 'map' or 'chooser'.")
        }
        app.openMainWindow(compact: false, viewMode: mode)
        return reply(["view": .string(mode.rawValue)])
    }

    private func patchSettings() -> Value {
        if let name = params["computer_name"]?.stringValue {
            app.computerName.choose(name)
        }
        if let compact = params["compact_mode"]?.boolValue {
            app.setMainWindowCompact(compact)
        }
        if let scheme = params["scheme_index"]?.intValue {
            app.appearance.selectScheme(scheme)
        }
        if let mode = params["appearance"]?.stringValue?.lowercased() {
            switch mode {
            case "light": app.appearance.selectMode(.light)
            case "dark": app.appearance.selectMode(.dark)
            case "system": app.appearance.selectMode(.system)
            default: break
            }
        }
        if let autoDecode = params["auto_decode_archives"]?.boolValue {
            app.setAutoDecodeArchivesOnUpload(autoDecode)
        }
        if let telemetry = params["telemetry_enabled"]?.boolValue {
            app.setTelemetryEnabled(telemetry)
        }
        if let crashReporting = params["crash_reporting_enabled"]?.boolValue {
            app.setCrashReportingEnabled(crashReporting)
        }
        return reply()
    }

    // MARK: - Chooser and Finder Windows

    private func refresh() throws -> Value {
        let target = params["target"]?.stringValue?.lowercased()
        if action.lowercased() == "browser.refresh" || target == "browser" {
            let session = try browser(for: "")
            session.refresh()
            return reply(["volume": .string(session.volumeName)])
        }
        app.startDiscovery()
        app.startBonjourDiscovery()
        if app.selectedChooserService == .remoteControl { app.refreshRemoteControlHosts() }
        if target == nil { app.activeBrowserSession?.refresh() }
        return reply()
    }

    private func connectSaved() throws -> Value {
        let name = params["name"]?.stringValue ?? ""
        guard let saved = app.savedServerStore.servers.first(where: {
            $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.key == name
        }) else {
            throw AfterTalkMCPError.invalidArgument("Saved server '\(name)' not found.")
        }
        app.connectSavedServer(saved)
        return reply(["name": .string(saved.name)])
    }

    private func navigate() throws -> Value {
        let session = try browser(for: " to navigate")
        if params["back"]?.boolValue == true || params["path"]?.stringValue == ".." {
            session.navigateBack()
            return reply(["direction": .string("back")])
        }
        guard let folderName = (params["folder"] ?? params["path"] ?? params["name"])?.stringValue, !folderName.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'params.folder' (or 'params.back: true') is required for navigate.")
        }
        var name = folderName
        if params["folder"] == nil, params["path"] != nil {
            // A typed path. The window shows one folder, so the path has to end in an item of it.
            let names = folderName.hasPrefix("/")
                ? MCPPathNormalizer.normalizeComponents(folderName, volumeName: session.volumeName)
                : session.pathComponents + AFPPath.names(inTyped: folderName)
            let isHere = names.count == session.pathComponents.count + 1
                && zip(names, session.pathComponents).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
            guard isHere, let last = names.last else {
                throw AfterTalkMCPError.invalidArgument(
                    "'\(folderName)' is not directly in the current Finder window. Navigate one folder at a time."
                )
            }
            name = last
        }
        func folder(named name: String) -> AFPFileInfo? {
            session.items.first { $0.isDirectory && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        guard let item = folder(named: name) else {
            throw AfterTalkMCPError.invalidArgument("Folder '\(name)' not found in current Finder window.")
        }
        session.navigateInto(item)
        return reply(["folder": .string(item.name)])
    }

    private func select() throws -> Value {
        let session = try browser(for: " for selection")
        if params["clear"]?.boolValue == true {
            session.selectedNodeIDs = []
            return reply(["selected_count": .int(0)])
        }
        let names = params["items"]?.arrayValue?.compactMap(\.stringValue)
            ?? param("item", "name")?.stringValue.map { [$0] } ?? []
        let matched = session.items.filter { item in
            names.contains { item.name.caseInsensitiveCompare($0) == .orderedSame }
        }
        session.selectedNodeIDs = Set(matched.map(\.nodeID))
        return reply(["selected_count": .int(matched.count)])
    }

    private func setView() throws -> Value {
        let session = try browser(for: " for set_view")
        let name = param("view", "mode")?.stringValue?.lowercased() ?? "icon"
        switch name {
        case "icon", "icons": session.viewMode = .icon
        case "list": session.viewMode = .list
        default:
            throw AfterTalkMCPError.invalidArgument("Invalid view mode '\(name)'. Expected 'icon' or 'list'.")
        }
        return reply(["view": .string(name)])
    }

    private func quickLook() throws -> Value {
        let window: any QuickLookWindow
        if let image = app.focusedDiskImageSession {
            window = image
        } else if let session = app.activeBrowserSession {
            window = session
        } else if let image = app.diskImageSessions.first(where: \.isOpen) {
            window = image
        } else {
            throw AfterTalkMCPError.invalidArgument("No open Finder or Disk Image browser window for quick_look.")
        }
        if params["close"]?.boolValue == true {
            window.closeContentViewer()
            return reply(["quick_look_open": .bool(false)])
        }
        if let step = params["step"]?.intValue, step != 0 {
            window.stepQuickLookSelection(delta: step)
        } else if let name = param("item", "name")?.stringValue {
            guard let item = window.quickLookOrderedItems.first(where: {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) else {
                throw AfterTalkMCPError.invalidArgument("No item is named '\(name)' in this window.")
            }
            window.selectedNodeIDs = [item.nodeID]
            window.openQuickLook(for: item, fullFile: false)
        } else {
            window.toggleQuickLook()
        }
        return reply([
            "quick_look_open": .bool(window.quickLook.isOpen),
            "quick_look_item": window.quickLook.isOpen ? .string(window.quickLook.fileName) : .null,
        ])
    }

    // MARK: - Network Map

    private func setMapOrientation() throws -> Value {
        let name = param("orientation", "mode")?.stringValue ?? ""
        let orientation: NetworkMapOrientation = switch name.lowercased() {
        case "topdown", "top_down", "top-down", "td": .topDown
        case "lefttoright", "left_to_right", "left-to-right", "lr": .leftToRight
        default:
            throw AfterTalkMCPError.invalidArgument("Invalid orientation '\(name)'. Expected 'topDown' or 'leftToRight'.")
        }
        app.setNetworkMapOrientation(orientation)
        return reply(["orientation": .string(orientation.rawValue)])
    }

    /// The node ID or title in the parameters.
    private var mapNodeName: String? { param("node_id", "id", "title")?.stringValue }

    private func mapNode(_ name: String?) throws -> NetworkMapNode {
        guard let name, let node = app.buildNetworkMapSnapshot().nodes.first(where: {
            $0.id == name || $0.title.caseInsensitiveCompare(name) == .orderedSame
        }) else {
            throw AfterTalkMCPError.invalidArgument(
                name.map { "Network Map node '\($0)' not found." } ?? "'params.node_id' is required for \(action)."
            )
        }
        return node
    }

    private func selectMapNode() throws -> Value {
        guard let name = mapNodeName, !name.isEmpty else {
            app.networkMapState.selectedNodeID = nil
            return reply(["node_id": .null])
        }
        let node = try mapNode(name)
        app.revealNetworkMapNode(node.id)
        app.networkMapState.selectedNodeID = node.id
        return reply(["node_id": .string(node.id)])
    }

    /// Opens or closes a zone, a router or the tunnels' item. Without "open", it changes to the other state.
    private func setMapNodeOpen() throws -> Value {
        let node = try mapNode(mapNodeName ?? app.networkMapState.selectedNodeID)
        guard let isOpen = node.isOpen else {
            throw AfterTalkMCPError.invalidArgument("'\(node.title)' can't be opened or closed.")
        }
        let open = param("open")?.boolValue ?? !isOpen
        app.setNetworkMapNode(node.id, open: open)
        return reply(["node_id": .string(node.id), "open": .bool(open)])
    }

    private func openMapInspector() throws -> Value {
        let node = try mapNode(mapNodeName ?? app.networkMapState.selectedNodeID)
        app.openNetworkMapInspector(for: node)
        return reply(["node_id": .string(node.id)])
    }

    private func openIconPicker() throws -> Value {
        let map = app.networkMapState
        let node = try mapNode(mapNodeName ?? map.inspectorNodeID ?? map.selectedNodeID)
        app.openNetworkMapInspector(for: node)
        map.pendingOpenIconPicker = true
        return reply(["node_id": .string(node.id)])
    }

    /// Without an icon, or with "automatic", AfterTalk chooses the icon again.
    private func setHostIcon() throws -> Value {
        let map = app.networkMapState
        let node = try mapNode(mapNodeName ?? map.inspectorNodeID ?? map.selectedNodeID)
        var icon: VintageHardwareIcon?
        if let name = param("icon", "hardware_icon")?.stringValue,
           !["", "automatic", "auto"].contains(name.lowercased()) {
            icon = VintageHardwareIcon.parse(name)
            if icon == nil {
                throw AfterTalkMCPError.invalidArgument("Unknown vintage hardware icon '\(name)'.")
            }
        }
        app.setHardwareIconOverride(icon, for: node)
        let updated = app.buildNetworkMapSnapshot().node(withID: node.id)
        return reply([
            "node_id": .string(node.id),
            "icon": .string((updated ?? node).icon.rawValue),
            "is_manual_icon_override": .bool(updated?.isManualIconOverride ?? (icon != nil)),
        ])
    }

    // MARK: - Remote Control

    private enum RemoteScreen {
        case timbuktu(TimbuktuRemoteScreenWindow)
        case ana(ANARemoteScreenWindow)

        var name: String {
            switch self {
            case .timbuktu: "timbuktu"
            case .ana: "ana"
            }
        }
        @MainActor var capture: RemoteScreenCaptureState {
            switch self {
            case .timbuktu(let window): window.capture
            case .ana(let window): window.capture
            }
        }
        @MainActor var computerName: String {
            switch self {
            case .timbuktu(let window): window.computerName
            case .ana(let window): window.computerName
            }
        }
    }

    private var focusedScreen: RemoteScreen? {
        switch app._focusedWindow {
        case .timbuktuRemoteScreen(let window): .timbuktu(window)
        case .anaRemoteScreen(let window): .ana(window)
        default: nil
        }
    }

    private func focusedScreen(for purpose: String) throws -> RemoteScreen {
        guard let screen = focusedScreen else {
            throw AfterTalkMCPError.invalidArgument("Focus a Remote Control window before \(purpose).")
        }
        return screen
    }

    private func sendKey() throws -> Value {
        guard let name = param("combo", "key")?.stringValue, let combo = ClassicMacSpecialKeyCombo.parse(name) else {
            throw AfterTalkMCPError.invalidArgument("'params.key' must be a valid Classic Mac special key combo (e.g. 'cmd+shift+3', 'cmd+opt+esc', 'cmd+power', 'cmd+tab', 'f1'-'f15', 'help', 'clear', 'del').")
        }
        guard let screen = focusedScreen
            ?? app.timbuktuService.remoteWindows.first(where: \.isOpen).map(RemoteScreen.timbuktu)
            ?? app.anaService.remoteWindows.first(where: \.isOpen).map(RemoteScreen.ana)
        else {
            throw AfterTalkMCPError.invalidArgument("No open Remote Control window.")
        }
        switch screen {
        case .timbuktu(let window): app.timbuktuService.sendSpecialKeyCombo(combo, to: window)
        case .ana(let window): app.anaService.sendSpecialKeyCombo(combo, to: window)
        }
        return reply(["protocol": .string(screen.name), "combo": .string(combo.rawValue)])
    }

    private func takeRemoteScreenshot() throws -> Value {
        let screen = try focusedScreen(for: "triggering remote_screenshot")
        let saved = screen.capture.saveScreenshot(computerName: screen.computerName)
        return reply(["protocol": .string(screen.name), "saved": .bool(saved)])
    }

    private func startRecording() throws -> Value {
        let screen = try focusedScreen(for: "starting recording")
        screen.capture.startRecording()
        return reply(["protocol": .string(screen.name), "is_recording": .bool(screen.capture.isRecording)])
    }

    private func stopRecording() throws -> Value {
        let screen = try focusedScreen(for: "stopping recording")
        screen.capture.stopRecordingAndExport(computerName: screen.computerName)
        return reply(["protocol": .string(screen.name), "is_recording": .bool(screen.capture.isRecording)])
    }
}
