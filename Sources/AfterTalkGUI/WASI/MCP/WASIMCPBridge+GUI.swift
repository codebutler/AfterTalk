// WASIMCPBridge+GUI.swift
// AfterTalkGUI
//
// `applescript_run`, `gui_state` and `gui_action`.

#if os(WASI)

import Foundation
import AfterTalkClient
import AFPProtocol
import AFPSession
import AppleNetworkAssistant
import AppleScriptEngine
import AppleTalkCore
import PPCToolbox
import Shared
import Utilities

extension WASIMCPBridge {
    // MARK: - AppleScript Tool (`applescript_run`)

    func handleAppleScriptRun(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let source = try reqString(args, "script")
        let checkOnly = args["check_only"]?.boolValue ?? false

        if checkOnly {
            let program = try AppleScriptParser.parse(source)
            return .successJSON(.object([
                "valid": true,
                "statement_count": .int(program.statements.count),
                "note": program.uncheckedNote.map { .string($0) } ?? .null,
            ]))
        }

        let execResult = try await AppleScriptInterpreter.run(source)
        return .successJSON(.object([
            "result": .string(execResult.value.appleScriptDescription),
            "logs": .array(execResult.logs.map(WASIJSONValue.string)),
        ]))
    }

    // MARK: - Platinum GUI Tools (`gui_state`, `gui_action`)

    func handleGUIState(caller: Caller) -> WASIMCPCallResult {
        guard let appState = boundAppState else {
            return .successJSON(.object(["ready": false]))
        }
        let mcp = appState.mcpService
        let sessionsJSON: [WASIJSONValue] = appState.browserSessions.filter(\.isOpen).map { s in
            .object([
                "window_id": .string(s.id.uuidString),
                "server_name": .string(s.serverName),
                "volume": .string(s.volumeName),
                "path": .string("/" + s.pathComponents.joined(separator: "/")),
                "item_count": .int(s.items.count),
                "selected_names": .array(s.selectedItems.map { .string($0.name) }),
                "quick_look_open": .bool(s.quickLook.isOpen),
                "quick_look_item": s.quickLook.isOpen ? .string(s.quickLook.fileName) : .null,
            ])
        }
        let discoveredJSON: [WASIJSONValue] = appState.discovery.nbpServers.map { s in
            .object([
                "object": .string(s.object),
                "type": .string(s.type),
                "zone": .string(s.zone),
                "address": .string("\(s.network).\(s.node).\(s.socket)"),
            ])
        }
        return .successJSON(.object([
            "ready": true,
            "runtime": "wasm32-unknown-wasip1",
            "node_address": WASIVirtualEnvironment.node.address.map { .string("\($0.network).\($0.node)") } ?? .null,
            "hosted_server": .string(WASIVirtualEnvironment.shared.hostedServerName),
            "windows": .object([
                "chooser": .bool(appState.showMainWindow),
                "main_window_view": .string(appState.mainWindowViewMode.rawValue),
                "network_map": .bool(appState.showMainWindow && !appState.isMainWindowCompact && appState.mainWindowViewMode == .map),
                "network_map_orientation": .string(appState.networkMapState.orientation.rawValue),
                "network_map_inspector": .bool(appState.networkMapState.isInspectorOpen),
                "settings": .bool(appState.showSettings),
                "mcp_activity": .bool(appState.mcpService.activityWindow.isOpen),
                "appletalk_tools": .bool(appState.showAppleTalkTools),
                "script_editor": .bool(appState.showScriptEditor),
            ]),
            "webmcp": .object([
                "listening": .bool(mcp.isListening),
                "browser_supported": .bool(mcp.webMCPBrowserSupported),
                "api_variant": .string(mcp.webMCPAPIVariant),
                "registered_tools": .int(mcp.registeredToolCount),
                "read_only": .bool(mcp.readOnly),
                "status_message": .string(mcp.statusMessage),
                "activity_count": .int(mcp.recentActivity.count),
            ]),
            "discovered_servers": .array(discoveredJSON),
            "finder_windows": .array(sessionsJSON),
            "active_afp_sessions": .array(
                afpSessions.values.filter { caller == .page || $0.caller == .agent }.map(\.id).sorted().map(WASIJSONValue.string)
            ),
            "active_ana_sessions": .array(anaSessions.keys.sorted().map(WASIJSONValue.string)),
        ]))
    }

    func handleGUIAction(args: [String: WASIJSONValue]) throws -> WASIMCPCallResult {
        guard let appState = boundAppState else {
            throw WASIMCPError.notFound("AfterTalk GUI is not initialized.")
        }
        let action = (try reqString(args, "action")).lowercased()
        switch action {
        case "open_window":
            let win = (try reqString(args, "window")).lowercased()
            switch win {
            case "main": appState.openMainWindow()
            case "network_map", "map": appState.openNetworkMapWindow()
            case "chooser": appState.openChooserWindow()
            case "mcp_activity": appState.openActivityWindow(of: appState.mcpService)
            case "settings": appState.openSettingsWindow()
            case "mcp_settings": appState.openSettingsWindow(.mcp)
            case "appletalk_tools": appState.openAppleTalkToolsWindow()
            case "script_editor": appState.openScriptEditorWindow()
            case "laserwriter_utility", "printer_utility": appState.openLaserWriterUtilityWindow()
            case "about": appState.openAboutDialog()
            default:
                throw WASIMCPError.invalidArgument("Unknown window '\(win)'.")
            }
            return .successJSON(.object(["action": "open_window", "window": .string(win), "ok": true]))

        case "close_window":
            let win = (try reqString(args, "window")).lowercased()
            switch win {
            case "chooser", "main": appState.showMainWindow = false
            case "mcp_activity": appState.mcpService.activityWindow.isOpen = false
            case "settings": appState.showSettings = false
            case "appletalk_tools": appState.showAppleTalkTools = false
            case "script_editor": appState.showScriptEditor = false
            case "laserwriter_utility", "printer_utility":
                appState.showLaserWriterUtility = false
                appState.laserWriterUtility.stop()
            case "about": appState.showAbout = false
            default:
                throw WASIMCPError.invalidArgument("Unknown window '\(win)'.")
            }
            return .successJSON(.object(["action": "close_window", "window": .string(win), "ok": true]))

        case "set_main_view":
            let mode = (try reqString(args, "view")).lowercased()
            switch mode {
            case "map": appState.openNetworkMapWindow()
            case "chooser": appState.openChooserWindow()
            default:
                throw WASIMCPError.invalidArgument("Expected view 'map' or 'chooser'.")
            }
            return .successJSON(.object(["action": "set_main_view", "view": .string(mode), "ok": true]))

        case "set_map_orientation":
            let raw = (try reqString(args, "orientation")).lowercased()
            let orientation: NetworkMapOrientation
            switch raw {
            case "topdown", "top_down", "top-down", "td": orientation = .topDown
            case "lefttoright", "left_to_right", "left-to-right", "lr": orientation = .leftToRight
            default:
                throw WASIMCPError.invalidArgument("Expected orientation 'topDown' or 'leftToRight'.")
            }
            appState.setNetworkMapOrientation(orientation)
            return .successJSON(.object(["action": "set_map_orientation", "orientation": .string(orientation.rawValue), "ok": true]))

        case "select_map_node":
            let query = args["node"]?.stringValue ?? args["id"]?.stringValue ?? ""
            let snap = appState.buildNetworkMapSnapshot()
            if query.isEmpty {
                appState.networkMapState.selectedNodeID = nil
                return .successJSON(.object(["action": "select_map_node", "node_id": .null, "ok": true]))
            }
            guard let matched = snap.nodes.first(where: { $0.id == query || $0.title.caseInsensitiveCompare(query) == .orderedSame }) else {
                throw WASIMCPError.notFound("Network Map node '\(query)' not found.")
            }
            appState.revealNetworkMapNode(matched.id)
            appState.networkMapState.selectedNodeID = matched.id
            return .successJSON(.object(["action": "select_map_node", "node_id": .string(matched.id), "ok": true]))

        case "set_map_node_open":
            let query = args["node"]?.stringValue ?? args["id"]?.stringValue ?? appState.networkMapState.selectedNodeID ?? ""
            let snap = appState.buildNetworkMapSnapshot()
            guard let matched = snap.nodes.first(where: { $0.id == query || $0.title.caseInsensitiveCompare(query) == .orderedSame }),
                  let isOpen = matched.isOpen else {
                throw WASIMCPError.notFound("No Network Map node '\(query)' that can be opened or closed.")
            }
            let open = args["open"]?.boolValue ?? !isOpen
            appState.setNetworkMapNode(matched.id, open: open)
            return .successJSON(.object(["action": "set_map_node_open", "node_id": .string(matched.id), "open": .bool(open), "ok": true]))

        case "open_map_inspector":
            let query = args["node"]?.stringValue ?? args["id"]?.stringValue ?? appState.networkMapState.selectedNodeID ?? ""
            let snap = appState.buildNetworkMapSnapshot()
            guard let matched = snap.nodes.first(where: { $0.id == query || $0.title.caseInsensitiveCompare(query) == .orderedSame }) else {
                throw WASIMCPError.notFound("Network Map node '\(query)' not found.")
            }
            appState.openNetworkMapInspector(for: matched)
            return .successJSON(.object(["action": "open_map_inspector", "node_id": .string(matched.id), "ok": true]))

        case "close_map_inspector":
            appState.closeNetworkMapInspector()
            return .successJSON(.object(["action": "close_map_inspector", "ok": true]))

        case "open_map_context_menu":
            let query = args["node"]?.stringValue ?? args["id"]?.stringValue ?? appState.networkMapState.selectedNodeID ?? ""
            let snap = appState.buildNetworkMapSnapshot()
            guard let matched = snap.nodes.first(where: { $0.id == query || $0.title.caseInsensitiveCompare(query) == .orderedSame }) else {
                throw WASIMCPError.notFound("Network Map node '\(query)' not found.")
            }
            appState.networkMapState.selectedNodeID = matched.id
            appState.networkMapState.contextMenuNodeID = matched.id
            appState.networkMapState.pendingOpenContextMenu = true
            return .successJSON(.object(["action": "open_map_context_menu", "node_id": .string(matched.id), "ok": true]))

        case "refresh_nbp":
            WASIVirtualEnvironment.shared.triggerNBPRefresh()
            return .successJSON(.object(["action": "refresh_nbp", "ok": true]))

        case "quick_look", "browser.quick_look":
            if let diskSession = appState.focusedDiskImageSession
                ?? (appState.activeBrowserSession == nil ? appState.diskImageSessions.first(where: \.isOpen) : nil) {
                if args["close"]?.boolValue == true {
                    diskSession.closeContentViewer()
                    return .successJSON(.object(["action": "quick_look", "quick_look_open": false, "ok": true]))
                }
                if let step = args["step"]?.intValue, step != 0 {
                    diskSession.stepQuickLookSelection(delta: step)
                } else if let name = (args["item"] ?? args["name"])?.stringValue,
                          let target = diskSession.quickLookOrderedItems.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    diskSession.selectedNodeIDs = [target.nodeID]
                    diskSession.openQuickLook(for: target)
                } else {
                    diskSession.toggleQuickLook()
                }
                return .successJSON(.object([
                    "action": "quick_look",
                    "quick_look_open": .bool(diskSession.quickLook.isOpen),
                    "quick_look_item": diskSession.quickLook.isOpen ? .string(diskSession.quickLook.fileName) : .null,
                    "ok": true,
                ]))
            }
            guard let session = appState.activeBrowserSession else {
                throw WASIMCPError.invalidArgument("No open Finder or Disk Image browser window for quick_look.")
            }
            if args["close"]?.boolValue == true {
                session.closeContentViewer()
                return .successJSON(.object(["action": "quick_look", "quick_look_open": false, "ok": true]))
            }
            if let step = args["step"]?.intValue, step != 0 {
                session.stepQuickLookSelection(delta: step)
            } else if let name = (args["item"] ?? args["name"])?.stringValue,
                      let target = session.quickLookOrderedItems.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                session.selectedNodeIDs = [target.nodeID]
                session.openQuickLook(for: target)
            } else {
                session.toggleQuickLook()
            }
            return .successJSON(.object([
                "action": "quick_look",
                "quick_look_open": .bool(session.quickLook.isOpen),
                "quick_look_item": session.quickLook.isOpen ? .string(session.quickLook.fileName) : .null,
                "ok": true,
            ]))

        case "set_appearance":
            let mode = (try reqString(args, "mode")).lowercased()
            switch mode {
            case "light": appState.appearance.selectMode(.light)
            case "dark": appState.appearance.selectMode(.dark)
            case "system": appState.appearance.selectMode(.system)
            default:
                throw WASIMCPError.invalidArgument("Expected appearance mode 'light', 'dark', or 'system'.")
            }
            return .successJSON(.object(["action": "set_appearance", "mode": .string(mode), "ok": true]))

        default:
            throw WASIMCPError.invalidArgument("Unsupported gui_action '\(action)'. Expected open_window, close_window, quick_look, refresh_nbp, or set_appearance.")
        }
    }
}

#endif
