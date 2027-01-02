// WASIMCPBridge+Catalog.swift
// AfterTalkGUI
//
// Descriptions and JSON schemas of the registered tools.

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
import ClassicMacFormats

extension WASIMCPBridge {
    // MARK: - Tool Schema Definitions

    static func objSchema(
        properties: [String: WASIJSONValue],
        required: [String] = []
    ) -> WASIJSONValue {
        var dict: [String: WASIJSONValue] = [
            "type": "object",
            "properties": .object(properties),
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map(WASIJSONValue.string))
        }
        return .object(dict)
    }

    static let readOnlyHints = WASIMCPToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: true,
        consequentialHint: false
    )

    static let mutatingHints = WASIMCPToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: true,
        consequentialHint: true
    )

    static let nonDestructiveHints = WASIMCPToolAnnotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: true,
        consequentialHint: false
    )

    static let catalog: [WASIMCPToolDescriptor] = [
        WASIMCPToolDescriptor(
            name: "talk_list_interfaces",
            description: "List AfterTalk's live browser virtual EtherTalk Phase 2 interface (wasm0), MAC address, acquired AppleTalk node address, and Ethernet frame counters.",
            inputSchema: objSchema(properties: [:]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "talk_discover",
            description: "Discover live Classic Mac emulators and services on the browser virtual EtherTalk Phase 2 AppleTalk LAN via NBP (AFPServer, MLS 2.0, LaserWriter, Workstation, or '=' for all).",
            inputSchema: objSchema(properties: [
                "nbp_object": ["type": "string", "description": "NBP object filter (default '=')."],
                "nbp_type": ["type": "string", "description": "NBP type filter ('AFPServer', 'MLS 2.0', 'LaserWriter', or '=' for all)."],
                "zone": ["type": "string", "description": "AppleTalk zone filter (default '*')."],
                "group_by_machine": ["type": "boolean", "description": "Group NBP entities by AppleTalk machine node (default true)."],
                "timeout_seconds": ["type": "number", "description": "Discovery window in seconds (default 1.5)."],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "talk_probe",
            description: "Probe a live Classic Mac on the virtual AppleTalk LAN: resolves NBP address, runs AEP Echo ping (RTT/loss), and queries unauthenticated AFP FPGetSrvrInfo.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "NBP name (e.g. 'Quadra 650', 'AfterTalk') or AppleTalk net.node[.socket]."],
                    "checks": ["type": "array", "items": ["type": "string"], "description": "Subset of ['resolve', 'ping', 'afp'] (default all)."],
                    "ping_count": ["type": "integer", "description": "AEP echo packet count (default 3, max 10)."],
                    "payload_size": ["type": "integer", "description": "AEP echo payload bytes (default 32)."],
                ],
                required: ["target"]
            ),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "talk_decode_packet",
            description: "Dissect raw hex or base64 EtherTalk Phase 2 / 802.3 SNAP frame or DDP datagram bytes using AfterTalk's pure-Swift AppleTalkPacketDecoder.",
            inputSchema: objSchema(
                properties: [
                    "data": ["type": "string", "description": "Hex or base64 encoded raw bytes."],
                    "layer": ["type": "string", "enum": ["ethernet_frame", "ddp_datagram"], "description": "Input framing layer (default 'ethernet_frame')."],
                ],
                required: ["data"]
            ),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_connect",
            description: "Connect and authenticate a live AFP 2.2 session over EtherTalk Phase 2 (ASP/ATP/DDP) to a Classic Mac on the browser LAN (e.g. 'Quadra 650' or 'AfterTalk'), list volumes, and optionally open a volume or Platinum Finder window.",
            inputSchema: objSchema(properties: [
                "server": ["type": "string", "description": "NBP server name (e.g. 'Quadra 650', 'Quadra 650:AFPServer@*', 'AfterTalk') or AppleTalk net.node[.socket]."],
                "saved_server": ["type": "string", "description": "Alias for 'server'."],
                "volume": ["type": "string", "description": "Optional volume name to open immediately (e.g. 'Macintosh HD')."],
                "volume_password": ["type": "string", "description": "Password of that volume, if it has one."],
                "read_only": ["type": "boolean", "description": "Open session in read-only mode."],
                "open_in_gui": ["type": "boolean", "description": "Also open a live Platinum Finder window inside AfterTalk for this volume."],
                "credentials": [
                    "type": "object",
                    "description": "Optional credentials: { mode: 'guest'|'password', username?, password? }.",
                ],
            ]),
            annotations: nonDestructiveHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_disconnect",
            description: "Cleanly close volumes and disconnect an active AFP session.",
            inputSchema: objSchema(
                properties: ["session_id": ["type": "string", "description": "AFP session ID returned by afp_connect."]],
                required: ["session_id"]
            ),
            annotations: nonDestructiveHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_volumes",
            description: "List, open, close, or query capacity statistics for volumes on an active AFP session.",
            inputSchema: objSchema(
                properties: [
                    "session_id": ["type": "string"],
                    "action": ["type": "string", "enum": ["list", "open", "close", "stats"]],
                    "volume": ["type": "string"],
                    "volume_password": ["type": "string", "description": "For 'open': the volume's password, if it has one."],
                ],
                required: ["session_id", "action"]
            ),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_ls",
            description: "List files and folders on a live Classic Mac AFP volume (using an active session_id from afp_connect, a FileTarget, or a direct server + volume shorthand such as server='Quadra 650', volume='Macintosh HD').",
            inputSchema: objSchema(properties: [
                "session_id": ["type": "string", "description": "Active AFP session ID from afp_connect."],
                "server": ["type": "string", "description": "Optional shorthand: NBP server name (e.g. 'Quadra 650') to connect as Guest automatically."],
                "volume": ["type": "string", "description": "Volume name (e.g. 'Macintosh HD')."],
                "path": ["type": "string", "description": "Folder path using '/' or HFS ':' separators (default '/')."],
                "include_hidden": ["type": "boolean", "description": "Include Classic Mac system/invisible folders (default false)."],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_stat",
            description: "Inspect Classic Mac file or folder metadata (data/resource fork sizes, 4CC Type/Creator, FinderInfo visibility, node ID, modified date) over AFP.",
            inputSchema: objSchema(properties: [
                "session_id": ["type": "string"],
                "server": ["type": "string"],
                "volume": ["type": "string"],
                "path": ["type": "string"],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_read_file",
            description: "Read a Classic Mac file's data or resource fork over AFP with automatic MacRoman + CR conversion for TEXT files.",
            inputSchema: objSchema(properties: [
                "session_id": ["type": "string"],
                "server": ["type": "string"],
                "volume": ["type": "string"],
                "path": ["type": "string"],
                "fork": ["type": "string", "enum": ["data", "resource"], "description": "Fork to read (default 'data')."],
                "encoding": ["type": "string", "enum": ["auto", "macroman", "utf8", "base64"], "description": "Output encoding (default 'auto')."],
                "offset": ["type": "integer"],
                "length": ["type": "integer"],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_write_file",
            description: "Create or overwrite a file on an active writable AFP session (auto-converting UTF-8/LF to MacRoman/CR by default). Overwriting keeps the file's resource fork, type and creator unless given.",
            inputSchema: objSchema(
                properties: [
                    "session_id": ["type": "string"],
                    "volume": ["type": "string"],
                    "path": ["type": "string"],
                    "content": ["type": "string"],
                    "encoding": ["type": "string", "enum": ["macroman", "utf8", "base64"]],
                    "file_type": ["type": "string", "description": "Optional 4-character HFS file type (e.g. 'TEXT')."],
                    "creator": ["type": "string", "description": "Optional 4-character HFS creator (e.g. 'ttxt')."],
                    "resource_fork": ["type": "string", "description": "Optional resource fork as base64."],
                    "finder_info": ["type": "string", "description": "Optional 32-byte Finder information as base64, as afp_stat returns it."],
                    "overwrite": ["type": "boolean"],
                    "create_parents": ["type": "boolean"],
                ],
                required: ["session_id", "path", "content"]
            ),
            annotations: mutatingHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_manage_entry",
            description: "Create a folder (mkdir), rename, move to another folder of the volume, or delete an entry on an active writable AFP session.",
            inputSchema: objSchema(
                properties: [
                    "session_id": ["type": "string"],
                    "action": ["type": "string", "enum": ["mkdir", "rename", "move", "delete"]],
                    "volume": ["type": "string"],
                    "path": ["type": "string"],
                    "destination": ["type": "string", "description": "New name for action='rename', or full new path for action='move'."],
                    "finder_info": ["type": "string", "description": "Optional 32-byte Finder information as base64 for action='mkdir', as afp_stat returns it."],
                ],
                required: ["session_id", "action", "path"]
            ),
            annotations: mutatingHints
        ),
        WASIMCPToolDescriptor(
            name: "ana_discover",
            description: "Discover Classic Macs running Apple Network Assistant (NBP 'MLS 2.0', DDP socket 0x27) on the browser virtual AppleTalk LAN.",
            inputSchema: objSchema(properties: [
                "zone": ["type": "string", "description": "AppleTalk zone filter (default '*')."],
                "timeout_seconds": ["type": "number", "description": "Discovery window in seconds (default 2.0)."],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "ana_command",
            description: "Run an Apple Network Assistant (ANA 3.6–4.0) workstation inspection or admin command (status, privileges, inventory, ping, message, lock, unlock, launch, empty_trash, restart, shutdown, sleep, disconnect).",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "NBP 'MLS 2.0' name or AppleTalk net.node[.socket]."],
                    "ana_session_id": ["type": "string"],
                    "action": [
                        "type": "string",
                        "enum": ["status", "privileges", "inventory", "ping", "message", "lock", "unlock", "launch", "empty_trash", "restart", "shutdown", "sleep", "disconnect"],
                    ],
                    "params": ["type": "object"],
                    "credentials": ["type": "object"],
                    "timeout_seconds": ["type": "number"],
                ],
                required: ["action"]
            ),
            annotations: mutatingHints
        ),
        WASIMCPToolDescriptor(
            name: "ana_screenshot",
            description: "Capture a live PNG screenshot of a Classic Mac workstation over Apple Network Assistant screen sharing (opcode 0x23/0x03/0x05), returning geometry JSON and an inline base64 PNG image block. If 'complete' is false, a slow Mac had not sent the whole screen and the missing parts are gray.",
            inputSchema: objSchema(properties: [
                "target": ["type": "string", "description": "NBP 'MLS 2.0' workstation name or AppleTalk net.node[.socket]."],
                "ana_session_id": ["type": "string"],
                "control_mode": ["type": "boolean"],
                "keep_session": ["type": "boolean"],
                "refresh": ["type": "boolean"],
                "use_tile_protocol": ["type": "boolean"],
                "timeout_seconds": ["type": "number"],
                "max_width": ["type": "integer"],
                "max_height": ["type": "integer"],
                "credentials": ["type": "object"],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "ana_input",
            description: "Send live Apple Network Assistant remote mouse and keyboard events (opcode 0x20) to drive a Classic Mac GUI, optionally returning an updated base64 PNG screenshot.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string"],
                    "ana_session_id": ["type": "string"],
                    "action": ["type": "string", "enum": ["move", "click", "double_click", "drag", "key", "type"]],
                    "x": ["type": "integer"],
                    "y": ["type": "integer"],
                    "to_x": ["type": "integer"],
                    "to_y": ["type": "integer"],
                    "steps": ["type": "integer"],
                    "key": ["type": "string"],
                    "text": ["type": "string"],
                    "modifiers": ["type": "array", "items": ["type": "string"]],
                    "capture_screenshot": ["type": "boolean"],
                    "settle_ms": ["type": "integer"],
                    "keep_session": ["type": "boolean"],
                    "max_width": ["type": "integer"],
                    "max_height": ["type": "integer"],
                    "credentials": ["type": "object"],
                    "timeout_seconds": ["type": "number"],
                ],
                required: ["action"]
            ),
            annotations: mutatingHints
        ),
        WASIMCPToolDescriptor(
            name: "ppc_list_ports",
            description: "List linkable Classic Mac applications (PPC Toolbox over AppleTalk ADSP or Mac OS 9 eppc:// over TCP 3031) on a remote host.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "NBP 'PPCToolBox' host name, AppleTalk net.node[.socket], or eppc://host[:3031]."],
                    "protocol": ["type": "string", "enum": ["appletalk", "eppc"], "description": "Optional transport override."],
                ],
                required: ["target"]
            ),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "applescript_run",
            description: "Parse and execute (or syntax-check) a Classic Mac OS AppleScript using AfterTalk's pure-Swift AppleScript interpreter inside WebAssembly.",
            inputSchema: objSchema(
                properties: [
                    "script": ["type": "string", "description": "AppleScript source code."],
                    "check_only": ["type": "boolean", "description": "If true, syntax-check only without executing (default false)."],
                ],
                required: ["script"]
            ),
            annotations: nonDestructiveHints
        ),
        WASIMCPToolDescriptor(
            name: "gui_state",
            description: "Inspect live AfterTalk Platinum GUI state: open windows, Finder sessions, discovered Classic Macs, active MCP sessions, and WebMCP registration status.",
            inputSchema: objSchema(properties: [:]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "gui_action",
            description: "Perform an action in the live AfterTalk Platinum GUI (windows, Network Map, quick_look, refresh_nbp, set_appearance).",
            inputSchema: objSchema(
                properties: [
                    "action": ["type": "string", "enum": [
                        "open_window", "close_window", "quick_look", "refresh_nbp", "set_appearance", "set_main_view",
                        "set_map_orientation", "select_map_node", "set_map_node_open", "open_map_inspector", "close_map_inspector",
                    ]],
                    "window": ["type": "string", "description": "Window name for open_window/close_window: chooser, mcp_activity, settings, mcp_settings, appletalk_tools, script_editor, about."],
                    "item": ["type": "string", "description": "Optional item name for quick_look."],
                    "step": ["type": "integer", "description": "Optional relative step (-1 or +1) for quick_look."],
                    "close": ["type": "boolean", "description": "Close Quick Look when true."],
                    "mode": ["type": "string", "enum": ["light", "dark", "system"], "description": "Appearance mode for set_appearance."],
                    "view": ["type": "string", "enum": ["map", "chooser"], "description": "View for set_main_view."],
                    "orientation": ["type": "string", "enum": ["topDown", "leftToRight"], "description": "Orientation for set_map_orientation."],
                    "node": ["type": "string", "description": "ID or title of a Network Map node for select_map_node, set_map_node_open and open_map_inspector."],
                    "open": ["type": "boolean", "description": "Whether set_map_node_open opens or closes the node. Without it, the node changes."],
                ],
                required: ["action"]
            ),
            annotations: nonDestructiveHints
        ),
    ]
}

#endif
