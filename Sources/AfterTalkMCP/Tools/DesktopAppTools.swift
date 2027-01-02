// DesktopAppTools.swift
// AfterTalkMCP
//
// The tools that read and control the AfterTalk desktop app on this computer (`gui_*`).

#if !os(WASI)
import Foundation
import MCP

/// `gui_get_state`: reads what the desktop app shows.
struct GUIGetStateTool: MCPToolHandler {
    let backend: any AfterTalkMCPBackend

    var definition: Tool {
        Tool(
            name: "gui_get_state",
            description: "Read any slice (or the full tree) of the LOCAL host AfterTalk desktop app's state: focused window, open Finder/DiskImage windows & selected items, Chooser, active alerts/notices, helper diagnostics, settings, and live services. Requires AfterTalk running with MCP Bridge enabled in Settings -> MCP; inspects the host GUI, not a remote Mac.",
            inputSchema: objSchema(properties: [
                "path": ["type": "string", "description": "Optional JSON-pointer/dotted path (e.g. 'focused', 'windows', 'windows/0/selection', 'chooser', 'settings', 'diagnostics', 'packet_monitor')."],
            ]),
            annotations: [.readOnly, .idempotent, .closedWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await backend.guiGetState(path: args["path"]?.stringValue))
    }
}

/// `gui_dispatch`: does one thing in the desktop app, such as opening a window.
struct GUIDispatchTool: MCPToolHandler {
    /// The actions of `gui_dispatch`. The app has other spellings of some, which need not be known.
    static let actions = [
        "open_window", "focus_window", "close_window", "navigate", "select", "quick_look", "refresh", "patch_settings",
        "set_view", "set_main_view", "toggle_compact_mode", "chooser.connect_saved", "network_map.set_orientation",
        "network_map.select_node", "network_map.set_open", "network_map.open_inspector", "network_map.close_inspector",
        "network_map.refresh_inspector", "network_map.set_host_icon", "network_map.open_icon_picker", "dismiss_alert",
        "clipboard_pull", "clipboard_push", "clipboard_type", "remote_send_key", "remote_screenshot",
        "remote_record_start", "remote_record_stop",
    ]

    let backend: any AfterTalkMCPBackend

    var definition: Tool {
        Tool(
            name: "gui_dispatch",
            description: "Dispatch a generic GUIAction onto the LOCAL host AfterTalk desktop app (windows, Finder navigation and selection, Quick Look, Chooser, Network Map, settings, clipboard and remote screens). Requires AfterTalk running with MCP Bridge enabled; controls the host GUI, not a remote Classic Mac (use ppc_send_event or ana_input for a remote Mac).",
            inputSchema: objSchema(
                properties: [
                    "action": ["type": "string", "enum": .array(Self.actions.map { .string($0) })],
                    "params": ["type": "object", "description": "{window, tab} for open_window, focus_window and close_window; {view: 'map'|'chooser'} for set_main_view; {node_id} (or title) for network_map.select_node, .open_inspector, .open_icon_picker and .set_host_icon (+ {icon}, 'automatic' to reset); {node_id, open} for network_map.set_open, which opens or closes a zone, a router or the item with all AURP tunnels (nodes with an 'open' state); {orientation: 'topDown'|'leftToRight'} for network_map.set_orientation; {compact} for toggle_compact_mode; {item} or {step} or {close} for quick_look; {items} or {clear} for select; {view: 'icon'|'list'} for set_view."],
                ],
                required: ["action"]
            ),
            annotations: [.nonDestructive, .closedWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await backend.guiDispatch(
            action: try reqString(args, "action"),
            params: args["params"]?.objectValue
        ))
    }
}

/// `gui_screenshot`: takes a picture of one of the desktop app's windows.
struct GUIScreenshotTool: MCPToolHandler {
    let backend: any AfterTalkMCPBackend

    var definition: Tool {
        Tool(
            name: "gui_screenshot",
            description: "Capture a live Platinum window framebuffer from the LOCAL host AfterTalk desktop app as a PNG ImageContent block. Requires AfterTalk running with MCP Bridge enabled. For capturing a REMOTE Classic Mac's display, use ana_screenshot instead.",
            inputSchema: objSchema(properties: [
                "window_id": ["type": "string", "description": "Optional window identifier (omit for currently focused window)."],
            ]),
            annotations: [.readOnly, .idempotent, .closedWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let (payload, png) = try await backend.guiScreenshot(windowID: args["window_id"]?.stringValue)
        return MCPValueCodec.result(payload, png: png)
    }
}
#endif
