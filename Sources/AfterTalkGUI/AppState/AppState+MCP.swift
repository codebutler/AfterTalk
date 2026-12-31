// AppState+MCP.swift
// AfterTalkGUI
//
// MCP window openers, generic `MCPInspectable` state-tree export, and
// `gui_dispatch` action routing on AppState.

import Foundation
import MCP
import AfterTalkClient
import AfterTalkMCP
import Shared
import SwiftImGui
import AFPProtocol
import AppleTalkP2P
import ClassicMacArchives
import Utilities

private typealias Value = MCP.Value

extension AppState {
    // MARK: - MCP Window Openers

    func openMCPSettingsWindow() {
        openSettingsWindow(tab: 10)
    }

    func openMCPActivityWindow() {
        showMCPActivity = true
        Task { await mcpService.refreshApprovalSnapshot() }
        SetWindowFocus.now(AfterTalkWindowID.mcpActivity)
    }

    /// Show (or bring to front) the Platinum "Agent Setup Instructions" window.
    /// - Parameters:
    ///   - source: Whether live HTTP endpoint settings come from Settings → MCP or the Setup Assistant draft.
    ///   - commandPath: Full path to `aft` shown in every snippet (resolved automatically when `nil`).
    func openMCPAgentInstructions(source: MCPAgentInstructionsSource = .settings, commandPath: String? = nil) {
        let resolved: String
        if let commandPath, !commandPath.isEmpty {
            resolved = commandPath
        } else if source == .setupWizard {
            resolved = setupWizard.mcpCommandPath(appState: self)
        } else {
            resolved = fskitService.resolvedMCPCommandPath(platform: mountUIPlatform)
        }
        mcpAgentInstructions.prepare(source: source, commandPath: resolved)
        showMCPAgentInstructions = true
        SetWindowFocus.now(AfterTalkWindowID.mcpAgentInstructions)
    }

    /// Close the Agent Setup Instructions window and reset any in-place "Copied!" confirmation.
    func closeMCPAgentInstructions() {
        showMCPAgentInstructions = false
        mcpAgentInstructions.clearCopied()
        if case .mcpAgentInstructions = _focusedWindow {
            _focusedWindow = nil
        }
    }

    // MARK: - Generic MCP State Tree (`aftertalk://gui/state/{+path}`)

    func buildMCPStateTree() -> MCP.Value {
        let focusedName: String = {
            switch _focusedWindow {
            case .mainWindow:
                if isMainWindowCompact { return "toolbar" }
                return mainWindowViewMode == .map ? "network_map" : "chooser"
            case .networkMapInspector: return "network_map_inspector"
            case .customizeToolbar: return "customize_toolbar"
            case .serverAddress: return "server_address"
            case .login: return "login"
            case .changePassword: return "change_password"
            case .volumeSelect: return "volume_select"
            case .browser(let s): return "browser:\(s.id.uuidString)"
            case .diskImage(let d): return "disk_image:\(d.id.uuidString)"
            case .diskImageContentViewer: return "disk_image_viewer"
            case .diskImageResourceViewer: return "disk_image_resources"
            case .textViewer: return "content_viewer"
            case .resourceViewer: return "resource_viewer"
            case .getInfo: return "get_info"
            case .connectionInfo: return "connection_info"
            case .errorAlert: return "error_alert"
            case .cleartextPassword: return "cleartext_password_alert"
            case .closeDuringTransfer: return "close_during_transfer_alert"
            case .widgetGallery: return "widget_gallery"
            case .settings: return "settings"
            case .appleShareActivity: return "appleshare_activity"
            case .backupActivity: return "backup_activity"
            case .printers: return "printers"
            case .laserWriterUtility: return "laserwriter_utility"
            case .mountedVolumes: return "mounted_volumes"
            case .appleTalkTools: return "appletalk_tools"
            case .routerActivity: return "router_activity"
            case .programLinking: return "program_linking"
            case .scriptEditor: return "script_editor"
            case .helperMonitor: return "helper_monitor"
            case .p2pActivity: return "p2p_activity"
            case .retroProxyLog: return "retro_proxy_log"
            case .timeActivity: return "time_activity"
            case .netBootActivity: return "netboot_activity"
            case .arapActivity: return "arap_activity"
            case .mcpActivity: return "mcp_activity"
            case .mcpAgentInstructions: return "mcp_agent_instructions"
            case .anaRemoteScreen(let win): return "ana_remote:\(win.id.uuidString)"
            case .anaTextChat(let win): return "ana_chat:\(win.id.uuidString)"
            case .timbuktuRemoteScreen(let win): return "timbuktu_remote:\(win.id.uuidString)"
            case .setupWizard: return "setup_wizard"
            case .about: return "about"
            case .updateDialog: return "update"
            case nil: return "none"
            }
        }()

        let browserValues: [Value] = browserSessions.filter(\.isOpen).map { s in
            .object([
                "id": .string(s.id.uuidString),
                "server_name": .string(s.serverName),
                "volume": .string(s.volumeName),
                "path": .string(AFPPath(components: s.pathComponents, isAbsolute: true).string),
                "view_mode": .string("\(s.viewMode)"),
                "read_only": .bool(s.isReadOnly),
                "is_loading": .bool(s.isLoading),
                "item_count": .int(s.items.count),
                "selected_names": .array(s.selectedItems.map { .string($0.name) }),
                "quick_look_open": .bool(s.quickLook.isOpen),
                "quick_look_item": s.quickLook.isOpen ? .string(s.quickLook.fileName) : .null,
                "error": .string(s.error),
            ])
        }

        let diskImageValues: [Value] = diskImageSessions.filter(\.isOpen).map { d in
            .object([
                "id": .string(d.id.uuidString),
                "source_name": .string(d.sourceName),
                "volume_name": .string(d.volume.volumeName),
                "path": .string(AFPPath(components: d.pathComponents, isAbsolute: true).string),
                "item_count": .int(d.items.count),
                "selected_count": .int(d.selectedNodeIDs.count),
                "quick_look_open": .bool(d.quickLook.isOpen),
                "quick_look_item": d.quickLook.isOpen ? .string(d.quickLook.fileName) : .null,
            ])
        }

        let remoteControlValues: [Value] =
            anaService.remoteWindows.filter(\.isOpen).map { w in
                .object([
                    "protocol": .string("ana"),
                    "id": .string(w.id.uuidString),
                    "computer_name": .string(w.computerName),
                    "control_mode": .bool(w.isControlMode),
                    "screen_locked": .bool(w.isScreenLocked),
                    "width": .int(w.screenWidth),
                    "height": .int(w.screenHeight),
                    "frame_count": .int(w.frameCount),
                    "is_recording": .bool(w.capture.isRecording),
                    "recorded_frames": .int(w.capture.recordedFrameCount),
                ])
            } + timbuktuService.remoteWindows.filter(\.isOpen).map { w in
                .object([
                    "protocol": .string("timbuktu"),
                    "id": .string(w.id.uuidString),
                    "computer_name": .string(w.computerName),
                    "control_mode": .bool(w.isControlMode),
                    "screen_locked": .bool(false),
                    "width": .int(w.screenWidth),
                    "height": .int(w.screenHeight),
                    "frame_count": .int(w.frameCount),
                    "is_recording": .bool(w.capture.isRecording),
                    "recorded_frames": .int(w.capture.recordedFrameCount),
                ])
            }

        let mapSnapshot = buildNetworkMapSnapshot()

        return .object([
            "focused": .string(focusedName),
            "windows": .object([
                "main_window": .bool(showMainWindow),
                "main_window_view": .string(mainWindowViewMode.rawValue),
                "compact_mode": .bool(isMainWindowCompact),
                "toolbar": .bool(showMainWindow),
                "customize_toolbar": .bool(showCustomizeToolbar),
                "network_map": .bool(showMainWindow && !isMainWindowCompact && mainWindowViewMode == .map),
                "chooser": .bool(isChooserBodyVisible),
                "setup_wizard": .bool(showSetupWizard),
                "about": .bool(showAbout),
                "settings": .bool(showSettings),
                "settings_tab": .int(Int(selectedSettingsTab)),
                "appleshare_activity": .bool(showAppleShareActivity),
                "backup_activity": .bool(showBackupActivity),
                "printers": .bool(showPrinters),
                "laserwriter_utility": .bool(showLaserWriterUtility),
                "mounted_volumes": .bool(showMountedVolumes),
                "appletalk_tools": .bool(showAppleTalkTools),
                "router_activity": .bool(showRouterActivity),
                "program_linking": .bool(showProgramLinking),
                "script_editor": .bool(showScriptEditor),
                "helper_monitor": .bool(showHelperMonitor),
                "p2p_activity": .bool(showP2PActivity),
                "retro_proxy_log": .bool(showRetroProxyLog),
                "time_activity": .bool(showTimeActivity),
                "netboot_activity": .bool(showNetBootActivity),
                "arap_activity": .bool(showARAPActivity),
                "mcp_activity": .bool(showMCPActivity),
                "mcp_agent_instructions": .bool(showMCPAgentInstructions),
                "ana_remote_windows": .int(anaService.remoteWindows.filter(\.isOpen).count),
                "ana_share_screen_active": .bool(anaService.shareScreen.isSharing),
                "ana_share_screen_target": .string(anaService.shareScreen.activeTargetName),
                "ana_chat_windows": .int(anaService.chatWindows.filter(\.isOpen).count),
                "timbuktu_remote_windows": .int(timbuktuService.remoteWindows.filter(\.isOpen).count),
                "remote_control_sessions": .array(remoteControlValues),
                "browsers": .array(browserValues),
                "disk_images": .array(diskImageValues),
            ]),
            "network_map": .object([
                "view_mode": .string(mainWindowViewMode.rawValue),
                "orientation": .string(networkMapState.orientation.rawValue),
                "node_count": .int(mapSnapshot.nodes.count),
                "device_count": .int(mapSnapshot.deviceCount),
                "zone_count": .int(mapSnapshot.zoneCount),
                "active_fabrics": .array(mapSnapshot.activeFabrics.map { .string($0.rawValue) }),
                "selected_node_id": networkMapState.selectedNodeID.map { .string($0) } ?? .null,
                "inspector_open": .bool(networkMapState.isInspectorOpen),
                "inspector_node_id": networkMapState.inspectorNodeID.map { .string($0) } ?? .null,
                "inspector_stage": networkMapState.remoteHostInspector.info.map { .string($0.stage.rawValue) } ?? .null,
                "inspector_title": networkMapState.remoteHostInspector.info.map { .string($0.title) } ?? .null,
                "custom_icon_override_count": .int(networkMapState.hardwareIconOverrides.count),
                "nodes": .array(mapSnapshot.nodes.map { n in
                    .object([
                        "id": .string(n.id),
                        "title": .string(n.title),
                        "kind": .string(n.kind.rawValue),
                        "icon": .string(n.icon.rawValue),
                        "is_manual_icon_override": .bool(n.isManualIconOverride),
                    ])
                }),
            ]),
            "chooser": .object([
                "service": .string({
                    switch selectedChooserService {
                    case .appleShare: return "AppleShare"
                    case .printers: return "Printers"
                    case .remoteControl: return "Remote Control"
                    }
                }()),
                "is_discovering": .bool(isDiscovering || isDiscoveringRemoteControl),
                "nbp_servers": .int(discoveredServers.count),
                "bonjour_servers": .int(bonjourServers.count),
                "slp_servers": .int(slpServers.count),
                "printers": .int(discoveredPrinters.count),
                "remote_control_hosts": .int(remoteControlHosts.count),
                "network_assistant_machines": .int(anaService.machines.count),
                "timbuktu_hosts": .int(timbuktuService.hosts.count),
                "program_linking_hosts": .int(ppcService.hosts.count + ppcService.manualEPPCHosts.count),
                "saved_servers": .array(savedServerStore.servers.map { .string($0.name) }),
                "discovery_error": .string(discoveryError),
            ]),
            "settings": .object([
                "default_interface": .string(selectedInterfaceName),
                "nbp_zone": .string(nbpZone),
                "enable_ltoudp": .bool(enableLToUDP),
                "enable_tashtalk": .bool(enableTashTalk),
                "auto_decode_archives": .bool(autoDecodeArchivesOnUpload),
                "telemetry_enabled": .bool(telemetryEnabled),
                "crash_reporting_enabled": .bool(crashReportingEnabled),
                "automatic_update_checks": .bool(updateService.automaticChecksEnabled),
                "install_channel": .string(updateService.detection.channel.rawValue),
                "scheme_index": .int(currentSchemeIndex),
                "appearance_mode": .int(Int(appearanceMode)),
                "pinned_toolbar_services": .array(
                    ToolbarServiceButton.allCases
                        .filter { pinnedToolbarServices.contains($0) }
                        .map { .string($0.rawValue) }
                ),
            ]),
            "diagnostics": .object([
                "error_alert_visible": .bool(showErrorAlert),
                "error_alert_title": .string(errorAlertTitle),
                "error_alert_message": .string(connectionError),
                "fskit_extension_status": .string(fskitService.extensionStatus.label),
                "helper_daemon_status": .string(fskitService.helperStatus.label),
            ]),
            "packet_monitor": .object([
                "is_capturing": .bool(packetMonitor.isCapturing),
                "interface": .string(packetMonitor.activeInterface),
                "buffered_count": .int(packetMonitor.packets.count),
                "total_captured": .int(Int(packetMonitor.totalCapturedCount)),
                "selected_packet_id": packetMonitor.selectedPacketID.map { .int(Int($0)) } ?? .null,
            ]),
            "services": .object([
                "file_sharing": .bool(fileSharingService.isRunning),
                "backups": .bool(backupService.isSchedulerRunning),
                "print_sharing": .bool(printSharingService.isRunning),
                "airprint_bridge": .bool(printSharingService.isAirPrintRunning),
                "router": .bool(routerService.isRunning),
                "macip": .bool(macIPGatewayService.isRunning),
                "time_server": .bool(timeServerService.isRunning),
                "netboot": .bool(netBootService.isRunning),
                "retro_proxy": .bool(retroProxyService.isAnyRunning),
                "arap": .bool(arapService.isRunning),
                "p2p": .bool(p2pService.snapshot.isRunning),
            ]),
            "mcp": .object([
                "enabled": .bool(mcpService.isEnabled),
                "listening": .bool(mcpService.isListening),
                "http_listening": .bool(mcpService.isHTTPListening),
                "http_port": .int(mcpService.boundHTTPPort),
                "read_only": .bool(mcpService.readOnly),
                "socket_path": .string(mcpService.socketPath),
                "pending_approvals": .int(mcpService.pendingApprovals.count),
                "approved_clients": .int(mcpService.approvedClients.count),
            ]),
        ])
    }

    // MARK: - Generic MCP Action Dispatch (`gui_dispatch`)

    func focusWindowByMCPName(_ name: String) {
        switch name.lowercased() {
        case "main", "main_window", "aftertalk": openMainWindow()
        case "network_map", "map": openNetworkMapWindow()
        case "toolbar": openMainWindow(compact: true)
        case "customize_toolbar": openCustomizeToolbarDialog()
        case "chooser": openChooserWindow()
        case "setup_wizard", "setup_assistant": openSetupWizard()
        case "about", "about_aftertalk": openAboutDialog()
        case "update", "software_update", "check_for_updates": openUpdateDialog()
        case "settings": openSettingsWindow()
        case "appleshare_activity": openAppleShareActivityWindow()
        case "backup_activity", "backups_activity": openBackupActivityWindow()
        case "backups", "backups_settings": openBackupsSettingsWindow()
        case "printers", "printing_activity": openPrintersWindow()
        case "laserwriter_utility", "printer_utility": openLaserWriterUtilityWindow()
        case "mounted_volumes": openMountedVolumesWindow()
        case "appletalk_tools", "network_inspector": openNetworkInspectorWindow()
        case "packet_monitor": openPacketMonitorWindow()
        case "appletalk_router", "router", "router_activity": openRouterActivityWindow()
        case "router_settings": openRouterSettingsWindow()
        case "program_linking", "ppc": openProgramLinkingWindow()
        case "script_editor", "applescript": openScriptEditorWindow()
        case "helper_monitor": openHelperMonitorWindow()
        case "p2p_activity", "peers_activity": openP2PActivityWindow()
        case "peers", "p2p", "p2p_settings", "peers_settings": openP2PSettingsWindow()
        case "retro_proxy_log", "proxy_activity": openRetroProxyLogWindow()
        case "time_activity": openTimeActivityWindow()
        case "netboot_activity": openNetBootActivityWindow()
        case "arap_activity": openARAPActivityWindow()
        case "mcp_activity": openMCPActivityWindow()
        case "mcp_agent_instructions", "agent_instructions": openMCPAgentInstructions()
        case "remote_control", "network_assistant", "ana": openRemoteControlWindow()
        default:
            if let browser = browserSessions.first(where: { $0.id.uuidString.lowercased() == name.lowercased() || $0.volumeName.lowercased() == name.lowercased() }) {
                SetWindowFocus.now("###browser_\(browser.id)")
            }
        }
    }

    func dispatchMCPGUIAction(action: String, params: [String: MCP.Value]) throws -> MCP.Value {
        switch action.lowercased() {
        case "open_window", "focus_window", "window.open", "window.focus":
            guard let target = (params["window"] ?? params["window_id"] ?? params["name"])?.stringValue, !target.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'params.window' is required for \(action).")
            }
            if target.lowercased() == "settings", let tab = params["tab"]?.intValue {
                openSettingsWindow(tab: Int32(tab))
            } else {
                focusWindowByMCPName(target)
            }
            return .object(["action": .string(action), "window": .string(target), "ok": .bool(true)])

        case "close_window", "window.close":
            if let target = (params["window"] ?? params["window_id"] ?? params["name"])?.stringValue?.lowercased() {
                switch target {
                case "main", "main_window", "aftertalk", "toolbar", "chooser":
                    stopDiscovery()
                    showMainWindow = false
                case "customize_toolbar": showCustomizeToolbar = false
                case "setup_wizard", "setup_assistant": setupWizard.skip(appState: self)
                case "about", "about_aftertalk": showAbout = false
                case "settings": showSettings = false
                case "mcp_activity": showMCPActivity = false
                case "mcp_agent_instructions", "agent_instructions": closeMCPAgentInstructions()
                case "appleshare_activity": showAppleShareActivity = false
                case "backup_activity", "backups_activity": showBackupActivity = false
                case "printers", "printing_activity": showPrinters = false
                case "laserwriter_utility", "printer_utility":
                    showLaserWriterUtility = false
                    laserWriterUtility.stop()
                case "mounted_volumes": showMountedVolumes = false
                case "appletalk_tools", "packet_monitor": showAppleTalkTools = false
                case "appletalk_router", "router", "router_activity": showRouterActivity = false
                case "program_linking": showProgramLinking = false
                case "script_editor", "applescript": showScriptEditor = false
                case "peers", "p2p", "p2p_activity", "peers_activity": showP2PActivity = false
                case "retro_proxy_log", "proxy_activity": showRetroProxyLog = false
                case "time_activity": showTimeActivity = false
                case "netboot_activity": showNetBootActivity = false
                case "arap_activity": showARAPActivity = false
                case "remote_control", "network_assistant", "ana":
                    stopDiscovery()
                    showMainWindow = false
                default: closeCurrentWindow()
                }
            } else {
                closeCurrentWindow()
            }
            return .object(["action": .string(action), "ok": .bool(true)])

        case "refresh", "chooser.refresh", "browser.refresh":
            let target = params["target"]?.stringValue?.lowercased()
            if action.lowercased() == "browser.refresh" || target == "browser" {
                guard let session = activeBrowserSession else {
                    throw AfterTalkMCPError.invalidArgument("No open Finder browser window.")
                }
                session.refresh()
                return .object(["action": .string(action), "volume": .string(session.volumeName), "ok": .bool(true)])
            }
            startDiscovery()
            startBonjourDiscovery()
            if selectedChooserService == .remoteControl {
                refreshRemoteControlHosts()
            }
            if target == nil, let session = activeBrowserSession {
                session.refresh()
            }
            return .object(["action": .string(action), "ok": .bool(true)])

        case "navigate":
            guard let session = activeBrowserSession else {
                throw AfterTalkMCPError.invalidArgument("No open Finder browser window to navigate.")
            }
            if params["back"]?.boolValue == true || params["path"]?.stringValue == ".." {
                session.navigateBack()
                return .object(["action": .string("navigate"), "direction": .string("back"), "ok": .bool(true)])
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
            return .object(["action": .string("navigate"), "folder": .string(item.name), "ok": .bool(true)])

        case "select":
            guard let session = activeBrowserSession else {
                throw AfterTalkMCPError.invalidArgument("No open Finder browser window for selection.")
            }
            if params["clear"]?.boolValue == true {
                session.selectedNodeIDs = []
                return .object(["action": .string("select"), "selected_count": .int(0), "ok": .bool(true)])
            }
            var wantedNames: [String] = []
            if let arr = params["items"]?.arrayValue {
                wantedNames = arr.compactMap(\.stringValue)
            } else if let single = (params["item"] ?? params["name"])?.stringValue {
                wantedNames = [single]
            }
            let matched = session.items.filter { item in
                wantedNames.contains { item.name.caseInsensitiveCompare($0) == .orderedSame }
            }
            session.selectedNodeIDs = Set(matched.map(\.nodeID))
            return .object(["action": .string("select"), "selected_count": .int(matched.count), "ok": .bool(true)])

        case "quick_look", "browser.quick_look":
            if let diskSession = focusedDiskImageSession
                ?? (activeBrowserSession == nil ? diskImageSessions.first(where: \.isOpen) : nil) {
                if params["close"]?.boolValue == true {
                    diskSession.closeContentViewer()
                    return .object(["action": .string(action), "quick_look_open": .bool(false), "ok": .bool(true)])
                }
                if let step = params["step"]?.intValue, step != 0 {
                    diskSession.stepQuickLookSelection(delta: step)
                } else if let name = (params["item"] ?? params["name"])?.stringValue,
                          let target = diskSession.quickLookOrderedItems.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    diskSession.selectedNodeIDs = [target.nodeID]
                    diskSession.openQuickLook(for: target)
                } else {
                    diskSession.toggleQuickLook()
                }
                return .object([
                    "action": .string(action),
                    "quick_look_open": .bool(diskSession.quickLook.isOpen),
                    "quick_look_item": diskSession.quickLook.isOpen ? .string(diskSession.quickLook.fileName) : .null,
                    "ok": .bool(true),
                ])
            }
            guard let session = activeBrowserSession else {
                throw AfterTalkMCPError.invalidArgument("No open Finder or Disk Image browser window for quick_look.")
            }
            if params["close"]?.boolValue == true {
                session.closeContentViewer()
                return .object(["action": .string(action), "quick_look_open": .bool(false), "ok": .bool(true)])
            }
            if let step = params["step"]?.intValue, step != 0 {
                session.stepQuickLookSelection(delta: step)
            } else if let name = (params["item"] ?? params["name"])?.stringValue,
                      let target = session.quickLookOrderedItems.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                session.selectedNodeIDs = [target.nodeID]
                session.openQuickLook(for: target)
            } else {
                session.toggleQuickLook()
            }
            return .object([
                "action": .string(action),
                "quick_look_open": .bool(session.quickLook.isOpen),
                "quick_look_item": session.quickLook.isOpen ? .string(session.quickLook.fileName) : .null,
                "ok": .bool(true),
            ])

        case "set_view":
            guard let session = activeBrowserSession else {
                throw AfterTalkMCPError.invalidArgument("No open Finder browser window for set_view.")
            }
            let modeStr = (params["view"] ?? params["mode"])?.stringValue?.lowercased() ?? "icon"
            switch modeStr {
            case "icon", "icons": session.viewMode = .icon
            case "list": session.viewMode = .list
            default:
                throw AfterTalkMCPError.invalidArgument("Invalid view mode '\(modeStr)'. Expected 'icon' or 'list'.")
            }
            return .object(["action": .string("set_view"), "view": .string(modeStr), "ok": .bool(true)])

        case "chooser.connect_saved":
            guard let name = params["name"]?.stringValue,
                  let saved = savedServerStore.servers.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.key == name }) else {
                throw AfterTalkMCPError.invalidArgument("Saved server '\(params["name"]?.stringValue ?? "")' not found.")
            }
            connectSavedServer(saved)
            return .object(["action": .string("chooser.connect_saved"), "name": .string(saved.name), "ok": .bool(true)])

        case "toggle_compact_mode", "window.zoom":
            if let compact = params["compact"]?.boolValue {
                setMainWindowCompact(compact)
            } else {
                toggleMainWindowCompactMode()
            }
            return .object(["action": .string(action), "compact_mode": .bool(isMainWindowCompact), "ok": .bool(true)])

        case "set_main_view", "main_window.set_view":
            let raw = (params["view"] ?? params["mode"])?.stringValue?.lowercased() ?? "map"
            guard let mode = MainWindowViewMode(rawValue: raw) else {
                throw AfterTalkMCPError.invalidArgument("Invalid main window view '\(raw)'. Expected 'map' or 'chooser'.")
            }
            openMainWindow(compact: false, viewMode: mode)
            return .object(["action": .string(action), "view": .string(mode.rawValue), "ok": .bool(true)])

        case "network_map.set_orientation":
            let raw = (params["orientation"] ?? params["mode"])?.stringValue ?? ""
            let parsed: NetworkMapOrientation
            switch raw.lowercased() {
            case "topdown", "top_down", "top-down", "td": parsed = .topDown
            case "lefttoright", "left_to_right", "left-to-right", "lr": parsed = .leftToRight
            default:
                throw AfterTalkMCPError.invalidArgument("Invalid orientation '\(raw)'. Expected 'topDown' or 'leftToRight'.")
            }
            setNetworkMapOrientation(parsed)
            return .object(["action": .string(action), "orientation": .string(parsed.rawValue), "ok": .bool(true)])

        case "network_map.select_node":
            let nodeID = (params["node_id"] ?? params["id"] ?? params["title"])?.stringValue
            let snap = buildNetworkMapSnapshot()
            if let nodeID, !nodeID.isEmpty {
                let matched = snap.nodes.first {
                    $0.id == nodeID || $0.title.caseInsensitiveCompare(nodeID) == .orderedSame
                }
                guard let matched else {
                    throw AfterTalkMCPError.invalidArgument("Network Map node '\(nodeID)' not found.")
                }
                networkMapState.selectedNodeID = matched.id
                return .object(["action": .string(action), "node_id": .string(matched.id), "ok": .bool(true)])
            }
            networkMapState.selectedNodeID = nil
            return .object(["action": .string(action), "node_id": .null, "ok": .bool(true)])

        case "network_map.open_inspector":
            let nodeID = (params["node_id"] ?? params["id"] ?? params["title"])?.stringValue ?? networkMapState.selectedNodeID
            let snap = buildNetworkMapSnapshot()
            guard let nodeID,
                  let matched = snap.nodes.first(where: { $0.id == nodeID || $0.title.caseInsensitiveCompare(nodeID) == .orderedSame }) else {
                throw AfterTalkMCPError.invalidArgument("No Network Map node found for Get Info inspector.")
            }
            openNetworkMapInspector(for: matched)
            return .object(["action": .string(action), "node_id": .string(matched.id), "ok": .bool(true)])

        case "network_map.close_inspector":
            closeNetworkMapInspector()
            return .object(["action": .string(action), "ok": .bool(true)])

        case "network_map.refresh_inspector":
            refreshRemoteHostInspector()
            return .object(["action": .string(action), "ok": .bool(true)])

        case "network_map.set_host_icon":
            let nodeID = (params["node_id"] ?? params["id"] ?? params["title"])?.stringValue ?? networkMapState.inspectorNodeID ?? networkMapState.selectedNodeID
            let snap = buildNetworkMapSnapshot()
            guard let nodeID,
                  let matched = snap.nodes.first(where: { $0.id == nodeID || $0.title.caseInsensitiveCompare(nodeID) == .orderedSame }) else {
                throw AfterTalkMCPError.invalidArgument("Network Map node '\(nodeID ?? "")' not found for set_host_icon.")
            }
            let rawIcon = (params["icon"] ?? params["hardware_icon"])?.stringValue
            let parsedIcon: VintageHardwareIcon?
            if let rawIcon, !rawIcon.isEmpty, rawIcon.lowercased() != "automatic", rawIcon.lowercased() != "auto" {
                guard let resolved = VintageHardwareIcon.parse(rawIcon) else {
                    throw AfterTalkMCPError.invalidArgument("Unknown vintage hardware icon '\(rawIcon)'.")
                }
                parsedIcon = resolved
            } else {
                parsedIcon = nil
            }
            setHardwareIconOverride(parsedIcon, for: matched)
            let updatedSnap = buildNetworkMapSnapshot()
            let updatedNode = updatedSnap.node(withID: matched.id)
            return .object([
                "action": .string(action),
                "node_id": .string(matched.id),
                "icon": .string(updatedNode?.icon.rawValue ?? matched.icon.rawValue),
                "is_manual_icon_override": .bool(updatedNode?.isManualIconOverride ?? (parsedIcon != nil)),
                "ok": .bool(true),
            ])

        case "network_map.open_icon_picker":
            let nodeID = (params["node_id"] ?? params["id"] ?? params["title"])?.stringValue ?? networkMapState.inspectorNodeID ?? networkMapState.selectedNodeID
            let snap = buildNetworkMapSnapshot()
            guard let nodeID,
                  let matched = snap.nodes.first(where: { $0.id == nodeID || $0.title.caseInsensitiveCompare(nodeID) == .orderedSame }) else {
                throw AfterTalkMCPError.invalidArgument("No Network Map node found for open_icon_picker.")
            }
            openNetworkMapInspector(for: matched)
            networkMapState.pendingOpenIconPicker = true
            return .object(["action": .string(action), "node_id": .string(matched.id), "ok": .bool(true)])
        case "patch_settings", "settings.set":
            if let compact = params["compact_mode"]?.boolValue {
                setMainWindowCompact(compact)
            }
            if let scheme = params["scheme_index"]?.intValue {
                selectScheme(scheme)
            }
            if let appearance = params["appearance"]?.stringValue?.lowercased() {
                switch appearance {
                case "light": selectAppearanceMode(.light)
                case "dark": selectAppearanceMode(.dark)
                case "system": selectAppearanceMode(.system)
                default: break
                }
            }
            if let autoDecode = params["auto_decode_archives"]?.boolValue {
                autoDecodeArchivesOnUpload = autoDecode
            }
            if let telemetry = params["telemetry_enabled"]?.boolValue {
                setTelemetryEnabled(telemetry)
            }
            if let crashReporting = params["crash_reporting_enabled"]?.boolValue {
                setCrashReportingEnabled(crashReporting)
            }
            return .object(["action": .string(action), "ok": .bool(true)])

        case "dismiss_alert", "alert.dismiss":
            dismissErrorAlert()
            return .object(["action": .string(action), "ok": .bool(true)])

        case "clipboard_pull":
            pullFocusedClipboard()
            return .object(["action": .string(action), "ok": .bool(true)])

        case "clipboard_push":
            pushFocusedClipboard()
            return .object(["action": .string(action), "ok": .bool(true)])

        case "clipboard_type":
            typeFocusedClipboard()
            return .object(["action": .string(action), "ok": .bool(true)])

        case "remote_send_key":
            guard let rawKey = (params["combo"] ?? params["key"])?.stringValue,
                  let combo = ClassicMacSpecialKeyCombo.parse(rawKey) else {
                throw AfterTalkMCPError.invalidArgument("'params.key' must be a valid Classic Mac special key combo (e.g. 'cmd+shift+3', 'cmd+opt+esc', 'cmd+power', 'cmd+tab', 'f1'-'f15', 'help', 'clear', 'del').")
            }
            switch _focusedWindow {
            case .timbuktuRemoteScreen(let win):
                timbuktuService.sendSpecialKeyCombo(combo, to: win)
                return .object(["action": .string(action), "protocol": .string("timbuktu"), "combo": .string(combo.rawValue), "ok": .bool(true)])
            case .anaRemoteScreen(let win):
                anaService.sendSpecialKeyCombo(combo, to: win)
                return .object(["action": .string(action), "protocol": .string("ana"), "combo": .string(combo.rawValue), "ok": .bool(true)])
            default:
                if let win = timbuktuService.remoteWindows.first(where: \.isOpen) {
                    timbuktuService.sendSpecialKeyCombo(combo, to: win)
                    return .object(["action": .string(action), "protocol": .string("timbuktu"), "combo": .string(combo.rawValue), "ok": .bool(true)])
                }
                if let win = anaService.remoteWindows.first(where: \.isOpen) {
                    anaService.sendSpecialKeyCombo(combo, to: win)
                    return .object(["action": .string(action), "protocol": .string("ana"), "combo": .string(combo.rawValue), "ok": .bool(true)])
                }
                throw AfterTalkMCPError.invalidArgument("No open Remote Control window.")
            }

        case "remote_screenshot":
            switch _focusedWindow {
            case .timbuktuRemoteScreen(let win):
                let saved = win.capture.saveScreenshot(computerName: win.computerName)
                return .object(["action": .string(action), "protocol": .string("timbuktu"), "saved": .bool(saved), "ok": .bool(true)])
            case .anaRemoteScreen(let win):
                let saved = win.capture.saveScreenshot(computerName: win.computerName)
                return .object(["action": .string(action), "protocol": .string("ana"), "saved": .bool(saved), "ok": .bool(true)])
            default:
                throw AfterTalkMCPError.invalidArgument("Focus a Remote Control window before triggering remote_screenshot.")
            }

        case "remote_record_start":
            switch _focusedWindow {
            case .timbuktuRemoteScreen(let win):
                win.capture.startRecording()
                return .object(["action": .string(action), "protocol": .string("timbuktu"), "is_recording": .bool(win.capture.isRecording), "ok": .bool(true)])
            case .anaRemoteScreen(let win):
                win.capture.startRecording()
                return .object(["action": .string(action), "protocol": .string("ana"), "is_recording": .bool(win.capture.isRecording), "ok": .bool(true)])
            default:
                throw AfterTalkMCPError.invalidArgument("Focus a Remote Control window before starting recording.")
            }

        case "remote_record_stop":
            switch _focusedWindow {
            case .timbuktuRemoteScreen(let win):
                win.capture.stopRecordingAndExport(computerName: win.computerName)
                return .object(["action": .string(action), "protocol": .string("timbuktu"), "is_recording": .bool(win.capture.isRecording), "ok": .bool(true)])
            case .anaRemoteScreen(let win):
                win.capture.stopRecordingAndExport(computerName: win.computerName)
                return .object(["action": .string(action), "protocol": .string("ana"), "is_recording": .bool(win.capture.isRecording), "ok": .bool(true)])
            default:
                throw AfterTalkMCPError.invalidArgument("Focus a Remote Control window before stopping recording.")
            }

        default:
            throw AfterTalkMCPError.invalidArgument("Unknown gui_dispatch action '\(action)'.")
        }
    }
}
