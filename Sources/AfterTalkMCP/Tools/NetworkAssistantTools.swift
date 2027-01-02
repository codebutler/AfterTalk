// NetworkAssistantTools.swift
// AfterTalkMCP
//
// The tools that control a Mac through Apple Network Assistant or early Apple Remote Desktop (`ana_*`).

#if !os(WASI)
import Foundation
import MCP

/// `ana_discover`: finds Macs that run the Network Assistant or Remote Desktop client.
struct ANADiscoverTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "ana_discover",
            description: "Discover remote Macs running Apple Network Assistant (ANA 3.6-4.0) or Apple Remote Desktop (ARD 1.0-1.2) via AppleTalk NBP 'MLS 2.0' (DDP socket 0x27) or IPv4 UDP port 3283 (unauthenticated 0x15->0x06 beacon). Remote Mac requirement: **Apple Network Assistant 3.6-4.0 Client** or **Apple Remote Desktop 1.0-1.2 Client** installed and enabled on the target Mac.",
            inputSchema: objSchema(properties: [
                "transport": transportSchema(),
                "host": ["type": "string", "description": "Optional IPv4 broadcast/unicast host for UDP discovery (default '255.255.255.255' when transport.type is 'udp')."],
                "port": ["type": "integer", "description": "UDP port (default 3283)."],
                "zone": ["type": "string", "description": "AppleTalk zone for NBP 'MLS 2.0' lookup (default '*')."],
                "timeout_seconds": ["type": "number", "description": "Discovery window in seconds (default 3.0)."],
            ]),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.anaDiscover(
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            host: args["host"]?.stringValue,
            port: try MCPArgument.optionalInteger(args["port"]?.intValue, name: "port", in: 1...UInt16.max),
            zone: args["zone"]?.stringValue,
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 3.0)
        ))
    }
}

/// `ana_command`: runs one administrator command on a Mac, such as a message, a lock or a restart.
struct ANACommandTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "ana_command",
            description: "Run a remote workstation admin/inspection command via Apple Network Assistant / ARD 1.x: read-only inspection (status, privileges, inventory, ping) or mutating admin actions (message, lock, unlock, launch, empty_trash, logout, restart, shutdown, sleep, wake, rename, wol). disconnect closes a session; read-only clients can close only sessions that a read-only client opened. Remote Mac requirement: **ANA 3.6-4.0 Client** or **ARD 1.0-1.2 Client** installed and enabled.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "IPv4 host[:port], AppleTalk address (net.node[.sock]), or NBP 'MLS 2.0' workstation name."],
                    "action": [
                        "type": "string",
                        "enum": ["status", "privileges", "inventory", "ping", "message", "lock", "unlock", "launch", "empty_trash", "logout", "restart", "shutdown", "sleep", "wake", "rename", "wol", "disconnect"],
                    ],
                    "ana_session_id": ["type": "string", "description": "Optional persistent ANA session ID returned by ana_screenshot or ana_input."],
                    "params": ["type": "object", "description": "Action-specific arguments (e.g. {body} for message, up to 255 characters, {message} for lock, {app, path, exact_path} for launch, {force} for restart/shutdown, {new_name} for rename, {mac, broadcast, port} for wol)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "RPC timeout in seconds (default 3.0)."],
                ],
                required: ["action"]
            ),
            annotations: [.openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool {
        let action = args["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return !StandaloneMCPBackend.readOnlyANACommands.contains(action)
    }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.anaCommand(
            target: args["target"]?.stringValue,
            action: try reqString(args, "action"),
            anaSessionID: args["ana_session_id"]?.stringValue,
            params: args["params"]?.objectValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 3.0)
        ))
    }
}

/// `ana_screenshot`: takes a picture of a Mac's screen.
struct ANAScreenshotTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "ana_screenshot",
            description: "Capture a live remote Mac display screenshot over Apple Network Assistant / ARD 1.x screen sharing (opcode 0x23/0x03/0x05) and return geometry metadata plus an inline PNG image block. If 'complete' is false, a slow Mac had not sent the whole screen within the timeout and the missing parts are gray: try again with a longer timeout_seconds. Remote Mac requirement: **ANA 3.6-4.0 Client** or **ARD 1.0-1.2 Client** installed and enabled with Observe/Control privileges.",
            inputSchema: objSchema(properties: [
                "target": ["type": "string", "description": "IPv4 host[:port], AppleTalk address, or NBP 'MLS 2.0' name (omit when reusing ana_session_id)."],
                "ana_session_id": ["type": "string", "description": "Optional persistent ANA session ID to capture from without re-handshaking."],
                "control_mode": ["type": "boolean", "description": "Negotiate interactive control mode (keeps session alive for follow-up ana_input calls; default false = observe only)."],
                "keep_session": ["type": "boolean", "description": "Keep the ANA screen-sharing session open and return ana_session_id for fast incremental captures/input."],
                "refresh": ["type": "boolean", "description": "Send opcode 0x23 sub=0x0C dirty-rect refresh on an already-observing session (default false)."],
                "use_tile_protocol": ["type": "boolean", "description": "Optional override: omit to auto-select legacy scanline rects for Classic ANA 3.x/4.0 and 32x32 RGB555 tiles for ARD 1.0+."],
                "timeout_seconds": ["type": "number", "description": "Maximum capture wait in seconds (default 4.0)."],
                "max_width": ["type": "integer", "description": "Optional maximum PNG width for aspect-preserving thumbnail downscaling."],
                "max_height": ["type": "integer", "description": "Optional maximum PNG height for aspect-preserving thumbnail downscaling."],
                "transport": transportSchema(),
                "credentials": credentialSchema(),
            ]),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let (payload, png) = try await standalone.anaScreenshot(try ANAScreenshotRequest(args))
        return MCPValueCodec.result(payload, png: png)
    }
}

/// `ana_input`: moves the mouse, clicks or types on a Mac.
struct ANAInputTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "ana_input",
            description: "Send authentic Apple Network Assistant / ARD 1.x remote mouse and keyboard events (opcode 0x20) to drive any Classic Mac or OS X GUI visually. Automatically enters control mode, reuses persistent ana_session_id across turns, and when capture_screenshot=true returns an updated inline PNG screenshot after settle_ms.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "IPv4 host[:port], AppleTalk address, or NBP 'MLS 2.0' name (omit when reusing ana_session_id)."],
                    "ana_session_id": ["type": "string", "description": "Optional persistent ANA session ID returned by ana_screenshot/ana_input."],
                    "action": ["type": "string", "enum": ["move", "click", "double_click", "mouse_down", "mouse_up", "drag", "key", "type"]],
                    "x": ["type": "integer", "description": "QuickDraw X coordinate (required for mouse actions)."],
                    "y": ["type": "integer", "description": "QuickDraw Y coordinate (required for mouse actions)."],
                    "to_x": ["type": "integer", "description": "Destination X coordinate for drag."],
                    "to_y": ["type": "integer", "description": "Destination Y coordinate for drag."],
                    "steps": ["type": "integer", "description": "Interpolation steps for drag (default 8)."],
                    "key": ["type": "string", "description": "Key name ('return', 'tab', 'escape', 'delete', 'forward_delete'/'del', 'help', 'clear', 'power', 'up', 'down', 'left', 'right', 'f1'-'f15'), special combo ('cmd+shift+3', 'cmd+shift+4', 'cmd+opt+esc', 'cmd+power', 'cmd+tab'), or single ASCII character for action='key'."],
                    "text": ["type": "string", "description": "ASCII text string to type character-by-character for action='type'."],
                    "modifiers": ["type": "array", "items": ["type": "string"], "description": "Optional Classic Mac modifiers: 'command', 'shift', 'option', 'control', 'capslock'."],
                    "capture_screenshot": ["type": "boolean", "description": "If true, wait settle_ms and return an updated inline PNG screenshot of the remote Classic Mac."],
                    "settle_ms": ["type": "integer", "description": "Delay in milliseconds before capturing post-input screenshot (default 250, from 50 to 5000)."],
                    "keep_session": ["type": "boolean", "description": "Keep the ANA control session open and return ana_session_id for follow-up input/screenshots (default true)."],
                    "max_width": ["type": "integer", "description": "Optional maximum PNG width when capture_screenshot=true."],
                    "max_height": ["type": "integer", "description": "Optional maximum PNG height when capture_screenshot=true."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "RPC/capture timeout in seconds (default 4.0)."],
                ],
                required: ["action"]
            ),
            annotations: [.destructive, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let (payload, png) = try await standalone.anaInput(try ANAInputRequest(args))
        return MCPValueCodec.result(payload, png: png)
    }
}

/// `ana_share_screen`: shows a screen, window or picture of this computer on a Mac.
struct ANAShareScreenTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "ana_share_screen",
            description: "Broadcast a live host display, specific host window (ScreenCaptureKit on macOS, Wayland grim PPM / X11 ffmpeg x11grab on Linux), or PNG/PPM image (file path or base64) onto a Classic Mac OS 8.1–9.2.2 or OS X workstation using authentic Apple Network Assistant 4.0 / ARD 1.x Share Screen (0x23 sub=4 + 0x03 tile/CLUT stream + 0x05 ARQ) for duration_seconds, then stop cleanly (0x23 sub=6). Pass list_sources=true to enumerate available host displays and visible windows without connecting.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "IPv4 host[:port], AppleTalk address, or NBP 'MLS 2.0' name (omit when reusing ana_session_id or when list_sources=true)."],
                    "ana_session_id": ["type": "string", "description": "Optional persistent ANA session ID returned by ana_screenshot/ana_input."],
                    "list_sources": ["type": "boolean", "description": "If true, enumerate and return available host displays & visible windows without starting a Share Screen broadcast."],
                    "source": ["type": "string", "enum": ["display", "window", "image"], "description": "Explicit source kind ('display', 'window', or 'image'). Inferred automatically from image_path/image_base64/window_id/window_title/display_index when omitted."],
                    "image_path": ["type": "string", "description": "Path to a PNG or binary P6 PPM image file to project onto the Classic Mac (works headlessly everywhere)."],
                    "image_base64": ["type": "string", "description": "Base64-encoded PNG image bytes to project onto the Classic Mac."],
                    "display_index": ["type": "integer", "description": "1-based host display index to capture when sharing a display (default 1)."],
                    "display_name": ["type": "string", "description": "Optional host display native ID or output name (e.g. 'HDMI-A-1') to capture."],
                    "window_id": ["type": "string", "description": "Platform window ID from list_sources=true to capture a specific window."],
                    "window_title": ["type": "string", "description": "Case-insensitive window title or app name substring to capture a specific window."],
                    "mode": ["type": "string", "enum": ["auto", "tile", "8bit", "16bit", "32bit"], "description": "Wire encoding mode (default 'auto')."],
                    "fps": ["type": "number", "description": "Target frames per second for live display/window streaming (default 5.0 for live capture, 1.0 for image)."],
                    "duration_seconds": ["type": "number", "description": "Broadcast duration in seconds before clean stop (default 3.0, max 60.0)."],
                    "scale_to_fit": ["type": "boolean", "description": "Scale source image/stream to fit the Classic Mac display bounds (default true)."],
                    "keep_session": ["type": "boolean", "description": "Keep the underlying ANA session open and return ana_session_id (default false)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "RPC timeout in seconds (default 5.0)."],
                ]
            ),
            annotations: [.destructive, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.anaShareScreen(try ANAShareScreenRequest(args)))
    }
}

/// `ana_copy_items`: copies files and folders of this computer to a Mac.
struct ANACopyItemsTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "ana_copy_items",
            description: "Push one or more local files or folders (preserving Classic Mac Data + Resource forks and FinderInfo, and transparently unwrapping MacBinary .bin / BinHex .hqx / AppleDouble ._*) to a Classic Mac or ARD workstation via authentic Apple Network Assistant Copy Items (opcodes 0x28/0x0F/0x2A/0x02/0x2B). Works even when AppleShare File Sharing is disabled. Supports authentic ANA 4.0 destinations (desktop, top, system, extensions, control-panels, preferences, apple-menu, documents, fonts, startup, shutdown, or custom HFS path), conflict policy (cancel/replace), and optional Copy and Open.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "IPv4 host[:port], AppleTalk address (net.node[.sock]), or NBP 'MLS 2.0' name (omit when reusing ana_session_id)."],
                    "ana_session_id": ["type": "string", "description": "Optional persistent ANA session ID."],
                    "local_paths": ["type": "array", "items": ["type": "string"], "description": "One or more local file or folder paths to copy."],
                    "destination": ["type": "string", "description": "Destination folder: desktop (default), top, system, extensions, control-panels, preferences, apple-menu, documents, fonts, startup, shutdown, or HFS path (e.g. 'Macintosh HD:Apps')."],
                    "conflict_policy": ["type": "string", "enum": ["cancel", "replace"], "description": "Behavior if item already exists on workstation: 'cancel' (default) or 'replace'."],
                    "copy_and_open": ["type": "boolean", "description": "If true, automatically open/launch the copied item on the workstation upon completion (default false)."],
                    "unwrap_archives": ["type": "boolean", "description": "Auto-unwrap MacBinary (.bin) and BinHex 4.0 (.hqx) files into dual-fork Mac files (default true)."],
                    "file_type": ["type": "string", "description": "Optional 4-character Mac File Type override (e.g. 'APPL', 'TEXT') for single-file pushes."],
                    "creator": ["type": "string", "description": "Optional 4-character Mac Creator Code override (e.g. 'ttxt') for single-file pushes."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "Session timeout in seconds (default 10.0)."],
                ],
                required: ["local_paths"]
            ),
            annotations: [.destructive, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.anaCopyItems(try ANACopyItemsRequest(args)))
    }
}

/// `ana_quit_apps`: quits all programs on a Mac.
struct ANAQuitAppsTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "ana_quit_apps",
            description: "Quit all running applications on a Classic Mac (leaving Finder open) or log out the console user on Mac OS X ARD 1.x via authentic Apple Network Assistant 4.0 opcode 0x41 (0-byte payload; requires openQuitLogout privilege 0x80000020).",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "IPv4 host[:port], AppleTalk address (net.node[.sock]), or NBP 'MLS 2.0' name (omit when reusing ana_session_id)."],
                    "ana_session_id": ["type": "string", "description": "Optional persistent ANA session ID."],
                    "app": ["type": "string", "description": "Optional specific application name (note: ANA 4.0 opcode 0x41 quits all apps; passing app returns an informative error pointing to Program Linking ppc_send_event)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "RPC timeout in seconds (default 6.0)."],
                ]
            ),
            annotations: [.destructive, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.anaQuitApps(
            target: args["target"]?.stringValue,
            anaSessionID: args["ana_session_id"]?.stringValue,
            appName: args["app"]?.stringValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 6.0)
        ))
    }
}

/// `ana_announce_audio`: plays sound or speech on a Mac.
struct ANAAnnounceAudioTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "ana_announce_audio",
            description: "Broadcast one-way Audio Announce (a .wav PCM file, synthesized sine tone, or Classic Mac two-note attention chime) to a remote Classic Mac's speaker using authentic Apple Network Assistant 4.0 opcodes 0x32 (516 B Audio Control) and 0x33 (<=512 B PCM/MACE 3:1/MACE 6:1 audio packets). Remote Mac requirement: **ANA 4.0 Client** installed and enabled with Send audio/text message privileges.",
            inputSchema: objSchema(properties: [
                "target": ["type": "string", "description": "IPv4 host[:port], AppleTalk address (net.node[.sock]), or NBP 'MLS 2.0' name (omit when reusing ana_session_id)."],
                "ana_session_id": ["type": "string", "description": "Optional persistent ANA session ID to reuse."],
                "file_path": ["type": "string", "description": "Optional path to a RIFF WAVE (.wav) PCM audio file to resample and broadcast."],
                "chime": ["type": "boolean", "description": "If true (or if neither file_path nor tone_hz is set), broadcast a two-note Classic Mac attention chime."],
                "tone_hz": ["type": "number", "description": "Optional sine tone frequency in Hz (e.g. 880) to synthesize and broadcast."],
                "duration_seconds": ["type": "number", "description": "Duration in seconds for synthesized tone_hz (default 0.75)."],
                "codec": ["type": "string", "enum": ["pcm", "mace3", "mace6"], "description": "Wire audio codec: 'pcm' (8-bit NONE), 'mace3' (MACE 3:1, default), or 'mace6' (MACE 6:1)."],
                "sample_rate_hz": ["type": "number", "description": "Target sample rate in Hz (default 22050)."],
                "gain": ["type": "number", "description": "Optional linear software gain multiplier (0.0-2.0, default 1.0)."],
                "transport": transportSchema(),
                "credentials": credentialSchema(),
                "timeout_seconds": ["type": "number", "description": "RPC timeout in seconds (default 3.0)."],
            ]),
            annotations: [.openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.anaAnnounceAudio(
            target: args["target"]?.stringValue,
            anaSessionID: args["ana_session_id"]?.stringValue,
            filePath: args["file_path"]?.stringValue,
            chime: args["chime"]?.boolValue ?? false,
            toneHz: args["tone_hz"]?.numericDoubleValue,
            durationSeconds: args["duration_seconds"]?.numericDoubleValue,
            codec: args["codec"]?.stringValue,
            sampleRateHz: args["sample_rate_hz"]?.numericDoubleValue,
            gain: args["gain"]?.numericDoubleValue,
            paceRealTime: args["pace_real_time"]?.boolValue ?? true,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 3.0)
        ))
    }
}

/// `ana_chat`: talks with the person at a Mac in a Network Assistant chat window.
struct ANAChatTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "ana_chat",
            description: "Run an authentic Apple Network Assistant 4.0 / ARD 1.0-1.2 real-time two-way Text Chat session (opcodes 0x0035/0x0036) with the 'Text Chat With Administrator' window on Mac OS 8.1-9.2.2 or Mac OS X. Supports actions: 'start' (open chat, optionally sending an initial message), 'send' (send a message line, optionally waiting for a reply), 'read' (read committed transcript messages and live peer_typing text), and 'close' (send 0x0035 sub=2 to dismiss the client chat window cleanly).",
            inputSchema: objSchema(
                properties: [
                    "action": [
                        "type": "string",
                        "enum": ["start", "send", "read", "close"],
                        "description": "Chat action: 'start', 'send', 'read', or 'close'.",
                    ],
                    "target": ["type": "string", "description": "IPv4 host[:port], AppleTalk address (net.node[.sock]), or NBP 'MLS 2.0' workstation name (omit when reusing ana_session_id)."],
                    "ana_session_id": ["type": "string", "description": "Persistent ANA session ID returned by ana_chat/ana_screenshot/ana_input."],
                    "message": ["type": "string", "description": "Message text to send (required for 'send', optional initial message for 'start'). Encoded in MacRoman on the wire."],
                    "admin_name": ["type": "string", "description": "Administrator computer name displayed on the Classic Mac ('Responses from \"<admin_name>\":', default 'AfterTalk')."],
                    "since_sequence": ["type": "integer", "description": "Optional message sequence cursor; returns only messages with sequence > since_sequence."],
                    "wait_seconds": ["type": "number", "description": "Optional seconds to wait for a remote reply or typing update before returning (default 0)."],
                    "disconnect_session": ["type": "boolean", "description": "When action='close', also disconnect the underlying ANA session (default false)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "RPC timeout in seconds (default 4.0)."],
                ],
                required: ["action"]
            ),
            annotations: [.openWorld]
        )
    }

    var unrecorded: Set<String> { ["message"] }

    func isMutating(_ args: [String: Value]) -> Bool {
        let action = args["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return action != "read"
    }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.anaChat(
            action: try reqString(args, "action"),
            target: args["target"]?.stringValue,
            anaSessionID: args["ana_session_id"]?.stringValue,
            message: args["message"]?.stringValue,
            adminName: args["admin_name"]?.stringValue,
            sinceSequence: args["since_sequence"]?.intValue.flatMap { $0 >= 0 ? UInt64($0) : nil },
            waitSeconds: args["wait_seconds"]?.numericDoubleValue,
            disconnectSession: args["disconnect_session"]?.boolValue ?? false,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 4.0)
        ))
    }
}
#endif
