// GUIStateTree.swift
// AfterTalkGUI
//
// What the app shows and runs, as the MCP resource `aftertalk://gui/state/{+path}`.

import AFPProtocol
import AfterTalkClient
import AfterTalkMCP
import AppleTalkP2P
import ClassicMacArchives
import Foundation
import MCP
import Shared
import SwiftImGui
import Utilities

private typealias Value = MCP.Value

/// Describes what the app shows and runs, as the MCP resource `aftertalk://gui/state/{+path}`.
@MainActor
struct GUIStateTree {
    let app: AppState

    var value: MCP.Value {
        .object([
            "focused": .string(focusedWindow),
            "windows": windows,
            "network_map": networkMap,
            "chooser": chooser,
            "settings": settings,
            "diagnostics": diagnostics,
            "packet_monitor": packetMonitor,
            "services": services,
            "mcp": mcp,
        ])
    }

    // MARK: - Windows

    /// The ID of the front window, which `gui_dispatch` takes as the name of a window.
    var focusedWindow: String {
        switch app._focusedWindow {
        case .mainWindow:
            if app.isMainWindowCompact { return "toolbar" }
            return app.mainWindowViewMode == .map ? "network_map" : "chooser"
        case .networkMapInspector: return "network_map_inspector"
        case .customizeToolbar: return "customize_toolbar"
        case .serverAddress: return "server_address"
        case .login: return "login"
        case .changePassword: return "change_password"
        case .anaPassword: return "network_assistant_login"
        case .timbuktuLogin: return "timbuktu_login"
        case .timbuktuFlashNote: return "timbuktu_flashnote"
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
        case .chatActivity: return "chat_activity"
        case .chatRoom(let window): return "chat_room:\(window.id.uuidString)"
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
        case .dialog(let id, _): return String(id.drop { $0 == "#" })
        case nil: return "none"
        }
    }

    /// The open chat windows. What people write is not in here: `list_messages` of the service gives the
    /// messages of this computer's room.
    private var chatWindows: [Value] {
        app.chatRoomService.windows.map { window in
            .object([
                "window_id": .string("chat_room:\(window.id.uuidString)"),
                "room": .string(window.title),
                "is_own": .bool(window.isOwn),
                "is_lobby": .bool(window.isLobby),
                "is_private": .bool(window.correspondent != nil),
                "joined": .bool(window.phase == .joined),
                "people": .array(window.people.filter { $0.kind != .computer && $0.computer?.isHere != false }.map { .string($0.name) }),
                "typing": .array(window.typing.map { .string($0) }),
                "lines": .int(window.lines.count),
            ])
        }
    }

    private var windows: Value {
        .object([
            "main_window": .bool(app.showMainWindow),
            "main_window_view": .string(app.mainWindowViewMode.rawValue),
            "compact_mode": .bool(app.isMainWindowCompact),
            "toolbar": .bool(app.showMainWindow),
            "customize_toolbar": .bool(app.showCustomizeToolbar),
            "network_map": .bool(app.showMainWindow && !app.isMainWindowCompact && app.mainWindowViewMode == .map),
            "chooser": .bool(app.isChooserBodyVisible),
            "setup_wizard": .bool(app.showSetupWizard),
            "about": .bool(app.showAbout),
            "settings": .bool(app.showSettings),
            "settings_tab": .int(Int(app.selectedSettingsTab)),
            "appleshare_activity": .bool(app.showAppleShareActivity),
            "backup_activity": .bool(app.showBackupActivity),
            "printers": .bool(app.showPrinters),
            "laserwriter_utility": .bool(app.showLaserWriterUtility),
            "mounted_volumes": .bool(app.showMountedVolumes),
            "appletalk_tools": .bool(app.showAppleTalkTools),
            "router_activity": .bool(app.showRouterActivity),
            "program_linking": .bool(app.showProgramLinking),
            "script_editor": .bool(app.showScriptEditor),
            "helper_monitor": .bool(app.showHelperMonitor),
            "p2p_activity": .bool(app.showP2PActivity),
            "retro_proxy_log": .bool(app.showRetroProxyLog),
            "time_activity": .bool(app.showTimeActivity),
            "chat_activity": .bool(app.showChatActivity),
            "chat_rooms": .array(chatWindows),
            "netboot_activity": .bool(app.showNetBootActivity),
            "arap_activity": .bool(app.showARAPActivity),
            "mcp_activity": .bool(app.showMCPActivity),
            "mcp_agent_instructions": .bool(app.showMCPAgentInstructions),
            "ana_remote_windows": .int(app.anaService.remoteWindows.filter(\.isOpen).count),
            "ana_share_screen_active": .bool(app.anaService.shareScreen.isSharing),
            "ana_share_screen_target": .string(app.anaService.shareScreen.activeTargetName),
            "ana_chat_windows": .int(app.anaService.chatWindows.filter(\.isOpen).count),
            "timbuktu_remote_windows": .int(app.timbuktuService.remoteWindows.filter(\.isOpen).count),
            "remote_control_sessions": .array(remoteScreens),
            "browsers": .array(browsers),
            "disk_images": .array(diskImages),
        ])
    }

    private var browsers: [Value] {
        app.browserSessions.filter(\.isOpen).map { s in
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
    }

    private var diskImages: [Value] {
        app.diskImageSessions.filter(\.isOpen).map { d in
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
    }

    private var remoteScreens: [Value] {
        app.anaService.remoteWindows.filter(\.isOpen).map { window in
            remoteScreen(
                "ana", id: window.id, name: window.computerName, controls: window.isControlMode,
                locked: window.isScreenLocked, width: window.screenWidth, height: window.screenHeight,
                frames: window.frameCount, capture: window.capture
            )
        } + app.timbuktuService.remoteWindows.filter(\.isOpen).map { window in
            remoteScreen(
                "timbuktu", id: window.id, name: window.computerName, controls: window.isControlMode,
                locked: false, width: window.screenWidth, height: window.screenHeight,
                frames: window.frameCount, capture: window.capture
            )
        }
    }

    private func remoteScreen(
        _ kind: String, id: UUID, name: String, controls: Bool, locked: Bool,
        width: Int, height: Int, frames: Int, capture: RemoteScreenCaptureState
    ) -> Value {
        .object([
            "protocol": .string(kind),
            "id": .string(id.uuidString),
            "computer_name": .string(name),
            "control_mode": .bool(controls),
            "screen_locked": .bool(locked),
            "width": .int(width),
            "height": .int(height),
            "frame_count": .int(frames),
            "is_recording": .bool(capture.isRecording),
            "recorded_frames": .int(capture.recordedFrameCount),
        ])
    }

    // MARK: - Contents

    private var networkMap: Value {
        let map = app.buildNetworkMapSnapshot()
        return .object([
            "view_mode": .string(app.mainWindowViewMode.rawValue),
            "orientation": .string(app.networkMapState.orientation.rawValue),
            "node_count": .int(map.nodes.count),
            "device_count": .int(map.deviceCount),
            "zone_count": .int(map.zoneCount),
            "active_fabrics": .array(map.activeFabrics.map { .string($0.rawValue) }),
            "selected_node_id": app.networkMapState.selectedNodeID.map { .string($0) } ?? .null,
            "inspector_open": .bool(app.networkMapState.isInspectorOpen),
            "inspector_node_id": app.networkMapState.inspectorNodeID.map { .string($0) } ?? .null,
            "inspector_stage": app.networkMapState.remoteHostInspector.info.map { .string($0.stage.rawValue) } ?? .null,
            "inspector_title": app.networkMapState.remoteHostInspector.info.map { .string($0.title) } ?? .null,
            "custom_icon_override_count": .int(app.networkMapState.hardwareIconOverrides.count),
            "nodes": .array(map.nodes.map { n in
                .object([
                    "id": .string(n.id),
                    "title": .string(n.title),
                    "subtitle": .string(n.subtitle),
                    "kind": .string(n.kind.rawValue),
                    "parent_id": n.parentID.map { .string($0) } ?? .null,
                    "open": n.isOpen.map { .bool($0) } ?? .null,
                    "icon": .string(n.icon.rawValue),
                    "is_manual_icon_override": .bool(n.isManualIconOverride),
                ])
            }),
        ])
    }

    private var chooser: Value {
        .object([
            "service": .string({
                switch app.selectedChooserService {
                case .appleShare: return "AppleShare"
                case .printers: return "Printers"
                case .remoteControl: return "Remote Control"
                case .chat: return "Chat"
                }
            }()),
            "is_discovering": .bool(app.discovery.nbp.isBrowsing || app.isDiscoveringRemoteControl),
            "nbp_servers": .int(app.discovery.nbpServers.count),
            "bonjour_servers": .int(app.discovery.bonjourServers.count),
            "slp_servers": .int(app.discovery.slpServers.count),
            "printers": .int(app.chooserPrinters.printers.count),
            "chat_rooms": .int(app.chatRooms.count),
            "remote_control_hosts": .int(app.remoteControlHosts.count),
            "network_assistant_machines": .int(app.anaService.machines.count),
            "timbuktu_hosts": .int(app.timbuktuService.hosts.count),
            "program_linking_hosts": .int(app.ppcService.hosts.count + app.ppcService.manualEPPCHosts.count),
            "saved_servers": .array(app.savedServerStore.servers.map { .string($0.name) }),
            "discovery_error": .string(app.discovery.errorMessage),
        ])
    }

    private var settings: Value {
        .object([
            "default_interface": .string(app.links.defaultInterface),
            "nbp_zone": .string("*"),
            "computer_name": .string(app.computerName.name),
            "enable_ltoudp": .bool(app.links.enableLToUDP),
            "enable_tashtalk": .bool(app.links.enableTashTalk),
            "auto_decode_archives": .bool(app.autoDecodeArchivesOnUpload),
            "telemetry_enabled": .bool(app.telemetryEnabled),
            "crash_reporting_enabled": .bool(app.crashReportingEnabled),
            "automatic_update_checks": .bool(app.updateService.automaticChecksEnabled),
            "install_channel": .string(app.updateService.detection.channel.rawValue),
            "scheme_index": .int(app.appearance.schemeIndex),
            "appearance_mode": .int(Int(app.appearance.mode)),
            "pinned_toolbar_services": .array(
                ToolbarServiceButton.allCases
                    .filter { app.pinnedToolbarServices.contains($0) }
                    .map { .string($0.rawValue) }
            ),
        ])
    }

    private var diagnostics: Value {
        .object([
            "error_alert_visible": .bool(app.showErrorAlert),
            "error_alert_title": .string(app.errorAlertTitle),
            "error_alert_message": .string(app.connectionError),
            "fskit_extension_status": .string(app.fskitService.extensionStatus.label),
            "helper_daemon_status": .string(app.fskitService.helperStatus.label),
        ])
    }

    private var packetMonitor: Value {
        .object([
            "is_capturing": .bool(app.packetMonitor.isCapturing),
            "interface": .string(app.packetMonitor.activeInterface),
            "buffered_count": .int(app.packetMonitor.packets.count),
            "total_captured": .int(Int(app.packetMonitor.totalCapturedCount)),
            "selected_packet_id": app.packetMonitor.selectedPacketID.map { .int(Int($0)) } ?? .null,
        ])
    }

    private var services: Value {
        .object([
            "file_sharing": .bool(app.fileSharingService.isRunning),
            "backups": .bool(app.backupService.isSchedulerRunning),
            "print_sharing": .bool(app.printSharingService.isRunning),
            "airprint_bridge": .bool(app.printSharingService.isAirPrintRunning),
            "router": .bool(app.routerService.isRunning),
            "macip": .bool(app.macIPGatewayService.isRunning),
            "time_server": .bool(app.timeServerService.isRunning),
            "chat": .bool(app.chatRoomService.isRunning),
            "netboot": .bool(app.netBootService.isRunning),
            "retro_proxy": .bool(app.retroProxyService.isAnyRunning),
            "arap": .bool(app.arapService.isRunning),
            "p2p": .bool(app.p2pService.snapshot.isRunning),
        ])
    }

    private var mcp: Value {
        .object([
            "enabled": .bool(app.mcpService.isEnabled),
            "listening": .bool(app.mcpService.isListening),
            "read_only": .bool(app.mcpService.readOnly),
            "socket_path": .string(app.mcpService.socketPath),
            "pending_approvals": .int(app.mcpService.pendingApprovals.count),
            "approved_clients": .int(app.mcpService.approvedClients.count),
        ])
    }
}
