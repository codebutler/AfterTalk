// MCPToolRegistrar+RemoteAndGUI.swift
// AfterTalkMCP
//
// Registers Program Linking / PPC Toolbox (`ppc_*`), Apple Network Assistant / ARD
// (`ana_*`), and Platinum GUI bridge (`gui_*`) tools under the `remote` and `gui` profiles.

#if !os(WASI)
import Foundation
public import AfterTalkClient
public import MCP

extension MCPToolRegistrar {
    static func registerRemote(_ ctx: Context) async {
        let backend = ctx.backend

        await ctx.add(Tool(
            name: "ppc_list_ports",
            description: "List running linkable applications on a Classic Mac via Program Linking / PPC Toolbox (AppleTalk ADSP or Mac OS 9 eppc:// TCP 3031) using IPCListPorts. Remote Mac requirement: built-in **Program Linking** enabled in Control Panels -> Sharing Setup / File Sharing (no third-party software needed; on Mac OS 9 also check 'Enable Program Linking clients to connect over TCP/IP' for eppc://) and the user enabled for Program Linking in Users & Groups.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "AppleTalk address/NBP name (PPCToolBox) or eppc://host[:3031]."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                ],
                required: ["target"]
            ),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            MCPValueCodec.result(try await backend.ppcListPorts(
                target: try reqString(args, "target"),
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"])
            ))
        }

        await ctx.add(Tool(
            name: "ppc_get_dictionary",
            description: "Fetch and parse a Classic Mac application's live Apple Event terminology dictionary via GetAETE ('ascr'/'gdte'), revealing its exact supported suites, commands, 4CC event codes, parameters, and object classes. Remote Mac requirement: built-in Program Linking enabled (same as ppc_list_ports).",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string"],
                    "port_name": ["type": "string", "description": "Linkable application port name from ppc_list_ports (e.g. 'Finder', 'SimpleText', 'Apple System Profiler')."],
                    "language": ["type": "integer", "description": "Optional Script Manager language code (default 0 = Roman/English)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                ],
                required: ["target", "port_name"]
            ),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let lang = Int16(clamping: args["language"]?.intValue ?? 0)
            return MCPValueCodec.result(try await backend.ppcGetDictionary(
                target: try reqString(args, "target"),
                portName: try reqString(args, "port_name"),
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                language: lang
            ))
        }

        await ctx.add(Tool(
            name: "ppc_send_event",
            description: "Send a Remote Apple Event over built-in Program Linking (oapp, odoc, quit, shut, rest, slep, empt, core/getd, or any 4CC event_class/event_id from ppc_get_dictionary) and return the decoded AEDesc reply. Supports string/int/bool/array parameters plus typed objects ({type:'type'|'enum', value:'4CC'} or AERecord maps). Remote Mac requirement: built-in Program Linking enabled.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string"],
                    "port_name": ["type": "string"],
                    "event_class": ["type": "string", "description": "4-character Apple Event class (e.g. 'aevt', 'fndr', 'core')."],
                    "event_id": ["type": "string", "description": "4-character Apple Event ID (e.g. 'oapp', 'quit', 'rest', 'shut', 'empt')."],
                    "parameters": ["type": "object", "description": "Optional map of 4CC parameter keywords (e.g. '----') to string/int/bool/array/typed-object values."],
                    "wait_reply": ["type": "boolean"],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                ],
                required: ["target", "port_name", "event_class", "event_id"]
            ),
            annotations: [.destructive, .openWorld]
        ), mutating: true) { args, _ in
            MCPValueCodec.result(try await backend.ppcSendEvent(
                target: try reqString(args, "target"),
                portName: try reqString(args, "port_name"),
                eventClass: try reqString(args, "event_class"),
                eventID: try reqString(args, "event_id"),
                parameters: args["parameters"]?.objectValue,
                waitReply: args["wait_reply"]?.boolValue ?? true,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"])
            ))
        }

        await ctx.add(Tool(
            name: "ppc_clipboard_get",
            description: "Read a Classic Mac's clipboard over Program Linking (EtherTalk PPC/ADSP or Mac OS 9 eppc:// TCP 3031) using Standard Additions ('Jons'/'gClp' with Core Suite 'pcli' fallback). Automatically converts MacRoman+CR 'TEXT' to UTF-8+LF and QuickDraw 'PICT' to an inline PNG image block. Remote Mac requirement: built-in Program Linking enabled.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "AppleTalk address/NBP name (PPCToolBox) or eppc://host[:3031]."],
                    "port_name": ["type": "string", "description": "Optional target linkable application (default 'Finder')."],
                    "requested_type": ["type": "string", "enum": ["auto", "text", "pict"], "description": "Optional preferred flavor ('auto', 'text', or 'pict'; default 'auto')."],
                    "timeout_seconds": ["type": "number", "description": "Reply timeout in seconds (default 15)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                ],
                required: ["target"]
            ),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let (payload, png) = try await backend.ppcClipboardGet(
                target: try reqString(args, "target"),
                portName: args["port_name"]?.stringValue,
                requestedType: args["requested_type"]?.stringValue,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 15.0
            )
            let extra: [Tool.Content] = png.map { [.image($0, mimeType: "image/png")] } ?? []
            return MCPValueCodec.result(payload, extraContent: extra)
        }

        await ctx.add(Tool(
            name: "ppc_clipboard_set",
            description: "Set a Classic Mac's clipboard over Program Linking (EtherTalk PPC/ADSP or Mac OS 9 eppc:// TCP 3031) using Standard Additions ('Jons'/'pClp' with Core Suite 'pcli' fallback). Automatically converts UTF-8+LF text to MacRoman+CR 'TEXT' and PNG images to QuickDraw Extended v2 'PICT'.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "AppleTalk address/NBP name (PPCToolBox) or eppc://host[:3031]."],
                    "port_name": ["type": "string", "description": "Optional target linkable application (default 'Finder')."],
                    "text": ["type": "string", "description": "UTF-8 text string to place on the remote Mac's clipboard."],
                    "image_path": ["type": "string", "description": "Optional local PNG or QuickDraw PICT file path to push as 'PICT'."],
                    "image_base64": ["type": "string", "description": "Optional base64-encoded PNG image bytes to push as 'PICT'."],
                    "timeout_seconds": ["type": "number", "description": "Reply timeout in seconds (default 15)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                ],
                required: ["target"]
            ),
            annotations: [.destructive, .openWorld]
        ), mutating: true) { args, _ in
            MCPValueCodec.result(try await backend.ppcClipboardSet(
                target: try reqString(args, "target"),
                portName: args["port_name"]?.stringValue,
                text: args["text"]?.stringValue,
                imagePath: args["image_path"]?.stringValue,
                imageBase64: args["image_base64"]?.stringValue,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 15.0
            ))
        }

        await ctx.add(Tool(
            name: "applescript_run",
            description: "Execute (or syntax-check) a multi-step Classic Mac OS AppleScript using AfterTalk's pure-Swift AppleScript interpreter over Program Linking (AppleTalk ADSP or Mac OS 9 eppc:// TCP 3031). Dynamically resolves commands, properties, object specifiers ('obj '), and 'whose' filter clauses ('test') against each remote application's live GetAETE ('ascr'/'gdte') dictionary and returns structured result, logs, event_log, and error info.",
            inputSchema: objSchema(
                properties: [
                    "script": ["type": "string", "description": "AppleScript source code to syntax-check or execute."],
                    "default_target": ["type": "string", "description": "Optional default Classic Mac host (NBP name, net.node.socket, or eppc://host[:3031]) used when `tell application \"...\"` omits `of machine`."],
                    "zone": ["type": "string", "description": "Optional default AppleTalk zone (default '*')."],
                    "check_only": ["type": "boolean", "description": "If true, only syntax-check the script without executing or opening network connections (default false)."],
                    "timeout_seconds": ["type": "number", "description": "Per-Apple-Event reply timeout in seconds (default 30)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                ],
                required: ["script"]
            ),
            annotations: [.openWorld]
        ), isMutating: { args in
            !(args["check_only"]?.boolValue ?? false)
        }) { args, _ in
            MCPValueCodec.result(try await backend.applescriptRun(
                script: try reqString(args, "script"),
                defaultTarget: args["default_target"]?.stringValue,
                zone: args["zone"]?.stringValue,
                checkOnly: args["check_only"]?.boolValue ?? false,
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 30.0,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"])
            ))
        }

        await ctx.add(Tool(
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
        )) { args, _ in
            MCPValueCodec.result(try await backend.anaDiscover(
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                host: args["host"]?.stringValue,
                port: args["port"]?.intValue.flatMap { UInt16(exactly: $0) },
                zone: args["zone"]?.stringValue,
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 3.0
            ))
        }

        await ctx.add(Tool(
            name: "ana_command",
            description: "Run a remote workstation admin/inspection command via Apple Network Assistant / ARD 1.x: read-only inspection (status, privileges, inventory, ping) or mutating admin actions (message, lock, unlock, launch, empty_trash, logout, restart, shutdown, sleep, wake, rename, wol, disconnect). Remote Mac requirement: **ANA 3.6-4.0 Client** or **ARD 1.0-1.2 Client** installed and enabled.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "IPv4 host[:port], AppleTalk address (net.node[.sock]), or NBP 'MLS 2.0' workstation name."],
                    "action": [
                        "type": "string",
                        "enum": ["status", "privileges", "inventory", "ping", "message", "lock", "unlock", "launch", "empty_trash", "logout", "restart", "shutdown", "sleep", "wake", "rename", "wol", "disconnect"],
                    ],
                    "ana_session_id": ["type": "string", "description": "Optional persistent ANA session ID returned by ana_screenshot or ana_input."],
                    "params": ["type": "object", "description": "Action-specific arguments (e.g. {title, body} for message, {message} for lock, {app, path, exact_path} for launch, {force} for restart/shutdown, {new_name} for rename, {mac, broadcast, port} for wol)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "RPC timeout in seconds (default 3.0)."],
                ],
                required: ["action"]
            ),
            annotations: [.openWorld]
        ), isMutating: { args in
            let action = args["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return !StandaloneMCPBackend.readOnlyANACommands.contains(action)
        }) { args, _ in
            MCPValueCodec.result(try await backend.anaCommand(
                target: args["target"]?.stringValue,
                action: try reqString(args, "action"),
                anaSessionID: args["ana_session_id"]?.stringValue,
                params: args["params"]?.objectValue,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 3.0
            ))
        }

        await ctx.add(Tool(
            name: "ana_screenshot",
            description: "Capture a live remote Mac display screenshot over Apple Network Assistant / ARD 1.x screen sharing (opcode 0x23/0x03/0x05) and return geometry metadata plus an inline PNG image block. Remote Mac requirement: **ANA 3.6-4.0 Client** or **ARD 1.0-1.2 Client** installed and enabled with Observe/Control privileges.",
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
        )) { args, _ in
            let (payload, png) = try await backend.anaScreenshot(
                target: args["target"]?.stringValue,
                anaSessionID: args["ana_session_id"]?.stringValue,
                controlMode: args["control_mode"]?.boolValue ?? false,
                keepSession: args["keep_session"]?.boolValue ?? false,
                refresh: args["refresh"]?.boolValue ?? false,
                useTileProtocol: args["use_tile_protocol"]?.boolValue,
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 4.0,
                maxWidth: args["max_width"]?.intValue,
                maxHeight: args["max_height"]?.intValue,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"])
            )
            return MCPValueCodec.result(payload, extraContent: [.image(png, mimeType: "image/png")])
        }

        await ctx.add(Tool(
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
                    "settle_ms": ["type": "integer", "description": "Delay in milliseconds before capturing post-input screenshot (default 250)."],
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
        ), mutating: true) { args, _ in
            let mods = args["modifiers"]?.arrayValue?.compactMap(\.stringValue)
            let (payload, png) = try await backend.anaInput(
                target: args["target"]?.stringValue,
                anaSessionID: args["ana_session_id"]?.stringValue,
                action: try reqString(args, "action"),
                x: args["x"]?.intValue,
                y: args["y"]?.intValue,
                toX: args["to_x"]?.intValue,
                toY: args["to_y"]?.intValue,
                steps: args["steps"]?.intValue,
                key: args["key"]?.stringValue,
                text: args["text"]?.stringValue,
                modifiers: mods,
                captureScreenshot: args["capture_screenshot"]?.boolValue ?? false,
                settleMilliseconds: args["settle_ms"]?.intValue,
                keepSession: args["keep_session"]?.boolValue ?? true,
                maxWidth: args["max_width"]?.intValue,
                maxHeight: args["max_height"]?.intValue,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 4.0
            )
            let extra: [Tool.Content] = png.map { [.image($0, mimeType: "image/png")] } ?? []
            return MCPValueCodec.result(payload, extraContent: extra)
        }

        await ctx.add(Tool(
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
        ), mutating: true) { args, _ in
            MCPValueCodec.result(try await backend.anaShareScreen(
                target: args["target"]?.stringValue,
                anaSessionID: args["ana_session_id"]?.stringValue,
                source: args["source"]?.stringValue,
                listSources: args["list_sources"]?.boolValue ?? false,
                imagePath: args["image_path"]?.stringValue,
                imageBase64: args["image_base64"]?.stringValue,
                displayIndex: args["display_index"]?.intValue,
                displayName: args["display_name"]?.stringValue,
                windowID: args["window_id"]?.stringValue,
                windowTitle: args["window_title"]?.stringValue,
                mode: args["mode"]?.stringValue,
                fps: args["fps"]?.numericDoubleValue,
                durationSeconds: args["duration_seconds"]?.numericDoubleValue ?? 3.0,
                scaleToFit: args["scale_to_fit"]?.boolValue ?? true,
                keepSession: args["keep_session"]?.boolValue ?? false,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 5.0
            ))
        }

        await ctx.add(Tool(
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
        ), mutating: true) { args, _ in
            let paths = args["local_paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return MCPValueCodec.result(try await backend.anaCopyItems(
                target: args["target"]?.stringValue,
                anaSessionID: args["ana_session_id"]?.stringValue,
                localPaths: paths,
                destination: args["destination"]?.stringValue,
                conflictPolicy: args["conflict_policy"]?.stringValue,
                copyAndOpen: args["copy_and_open"]?.boolValue ?? false,
                unwrapArchives: args["unwrap_archives"]?.boolValue ?? true,
                fileType: args["file_type"]?.stringValue,
                creator: args["creator"]?.stringValue,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 10.0
            ))
        }

        await ctx.add(Tool(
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
        ), mutating: true) { args, _ in
            MCPValueCodec.result(try await backend.anaQuitApps(
                target: args["target"]?.stringValue,
                anaSessionID: args["ana_session_id"]?.stringValue,
                appName: args["app"]?.stringValue,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 6.0
            ))
        }

        await ctx.add(Tool(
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
        ), mutating: true) { args, _ in
            MCPValueCodec.result(try await backend.anaAnnounceAudio(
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
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 3.0
            ))
        }

        await ctx.add(Tool(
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
        ), isMutating: { args in
            let action = args["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return action != "read"
        }) { args, _ in
            MCPValueCodec.result(try await backend.anaChat(
                action: try reqString(args, "action"),
                target: args["target"]?.stringValue,
                anaSessionID: args["ana_session_id"]?.stringValue,
                message: args["message"]?.stringValue,
                adminName: args["admin_name"]?.stringValue,
                sinceSequence: args["since_sequence"]?.intValue.flatMap { $0 >= 0 ? UInt64($0) : nil },
                waitSeconds: args["wait_seconds"]?.numericDoubleValue,
                disconnectSession: args["disconnect_session"]?.boolValue ?? false,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 4.0
            ))
        }
        // MARK: Timbuktu Pro (`timbuktu_*`)

        await ctx.add(Tool(
            name: "timbuktu_discover",
            description: "Discover Classic Macs running Farallon / Netopia Timbuktu Pro (including pre-ANA System 7.5.5 / 7.6.1 hosts) via AppleTalk NBP ('Timbuktu Host', 'Timbuktu Host Windows', 'Timbuktu').",
            inputSchema: objSchema(properties: [
                "transport": transportSchema(),
                "zone": ["type": "string", "description": "AppleTalk zone for NBP lookup (default '*')."],
                "timeout_seconds": ["type": "number", "description": "Discovery timeout in seconds (default 2.5)."],
            ]),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            MCPValueCodec.result(try await backend.timbuktuDiscover(
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                zone: args["zone"]?.stringValue,
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 2.5
            ))
        }

        await ctx.add(Tool(
            name: "timbuktu_info",
            description: "Query a Timbuktu Pro host's identity, protocol version, auth method (double-pass DES or legacy scrambled), and Guest/Registered User privileges via 0x0023/0x00 (with legacy 0x0020 fallback) over AppleTalk ATP or TCP/IP UDP 407.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "AppleTalk address ('net.node.socket'), NBP 'Timbuktu Host' name, or IP/hostname ('timbuktu://host[:407]')."],
                    "service": ["type": "string", "enum": ["control", "observe", "send", "exchange"], "description": "Service capability to inspect (default 'observe')."],
                    "transport": transportSchema(),
                    "timeout_seconds": ["type": "number", "description": "Transaction timeout in seconds (default 5.0)."],
                ],
                required: ["target"]
            ),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            MCPValueCodec.result(try await backend.timbuktuInfo(
                target: try reqString(args, "target"),
                service: args["service"]?.stringValue,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 5.0
            ))
        }

        await ctx.add(Tool(
            name: "timbuktu_screenshot",
            description: "Capture a live screen observation frame from a Classic Mac running Timbuktu Pro over AppleTalk ADSP or TCP/IP (decoding native QDP 1/4/8/16/32-bit QuickDraw streams) and return geometry metadata plus an inline PNG image.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "AppleTalk address, NBP name, or IP/hostname."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "settle_ms": ["type": "integer", "description": "Wait duration in ms for trailing QDP paint bands (default 600)."],
                    "timeout_seconds": ["type": "number", "description": "Session & capture timeout in seconds (default 8.0)."],
                ],
                required: ["target"]
            ),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let (payload, png) = try await backend.timbuktuScreenshot(
                target: try reqString(args, "target"),
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                settleMilliseconds: args["settle_ms"]?.intValue,
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 8.0
            )
            return MCPValueCodec.result(payload, extraContent: [.image(png, mimeType: "image/png")])
        }

        await ctx.add(Tool(
            name: "timbuktu_input",
            description: "Inject Timbuktu Pro Control-mode mouse (move, click, double_click) or keyboard (key, type) events into a remote Classic Mac (including special Classic Mac combos like cmd+shift+3, cmd+shift+4, cmd+opt+esc, cmd+power, cmd+tab, f1-f15, help, clear, del), optionally capturing an updated inline PNG screenshot.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "AppleTalk address, NBP name, or IP/hostname."],
                    "action": ["type": "string", "enum": ["move", "click", "double_click", "key", "type"]],
                    "x": ["type": "integer", "description": "QuickDraw X coordinate (required for move/click/double_click)."],
                    "y": ["type": "integer", "description": "QuickDraw Y coordinate (required for move/click/double_click)."],
                    "key": ["type": "string", "description": "Key name ('return', 'tab', 'escape', 'delete', 'forward_delete'/'del', 'help', 'clear', 'power', 'f1'-'f15'), special combo ('cmd+shift+3', 'cmd+shift+4', 'cmd+opt+esc', 'cmd+power', 'cmd+tab'), or single ASCII character for action='key'."],
                    "text": ["type": "string", "description": "Text to type character-by-character for action='type'."],
                    "modifiers": ["type": "array", "items": ["type": "string"], "description": "Optional Classic Mac modifiers: command, shift, option, control, capslock."],
                    "capture_screenshot": ["type": "boolean", "description": "Return an updated inline PNG screenshot after injecting input."],
                    "settle_ms": ["type": "integer", "description": "Post-input settle delay in ms before screenshot (default 400)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "Session timeout in seconds (default 8.0)."],
                ],
                required: ["target", "action"]
            ),
            annotations: [.destructive, .openWorld]
        ), mutating: true) { args, _ in
            let mods = args["modifiers"]?.arrayValue?.compactMap(\.stringValue)
            let (payload, png) = try await backend.timbuktuInput(
                target: try reqString(args, "target"),
                action: try reqString(args, "action"),
                x: args["x"]?.intValue,
                y: args["y"]?.intValue,
                key: args["key"]?.stringValue,
                text: args["text"]?.stringValue,
                modifiers: mods,
                captureScreenshot: args["capture_screenshot"]?.boolValue ?? false,
                settleMilliseconds: args["settle_ms"]?.intValue,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 8.0
            )
            let extra: [Tool.Content] = png.map { [.image($0, mimeType: "image/png")] } ?? []
            return MCPValueCodec.result(payload, extraContent: extra)
        }

        await ctx.add(Tool(
            name: "timbuktu_flashnote",
            description: "Deliver a Timbuktu Pro FlashNote instant message (and optional local file attachments) over Service ID 2 to a Classic Mac.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "AppleTalk address, NBP name, or IP/hostname."],
                    "message": ["type": "string", "description": "FlashNote message body (MacRoman, CR-delimited on the wire)."],
                    "attachments": ["type": "array", "items": ["type": "string"], "description": "Optional local file path(s) to attach to the FlashNote."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "Transfer timeout in seconds (default 10.0)."],
                ],
                required: ["target", "message"]
            ),
            annotations: [.destructive, .openWorld]
        ), mutating: true) { args, _ in
            MCPValueCodec.result(try await backend.timbuktuFlashNote(
                target: try reqString(args, "target"),
                message: try reqString(args, "message"),
                attachments: args["attachments"]?.arrayValue?.compactMap(\.stringValue),
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 10.0
            ))
        }

        await ctx.add(Tool(
            name: "timbuktu_clipboard_get",
            description: "Pull the remote Classic Mac's Scrap Manager clipboard over Timbuktu Pro Service 4 ('clipboard', version 2). Automatically converts MacRoman+CR 'TEXT' to UTF-8+LF and QuickDraw 'PICT' to an inline PNG image block.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "AppleTalk address, NBP name, or IP/hostname."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "Transfer timeout in seconds (default 15.0)."],
                ],
                required: ["target"]
            ),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let (payload, png) = try await backend.timbuktuClipboardGet(
                target: try reqString(args, "target"),
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 15.0
            )
            let extra: [Tool.Content] = png.map { [.image($0, mimeType: "image/png")] } ?? []
            return MCPValueCodec.result(payload, extraContent: extra)
        }

        await ctx.add(Tool(
            name: "timbuktu_clipboard_set",
            description: "Push UTF-8 text and/or a PNG/PICT image to a remote Classic Mac's Scrap Manager clipboard over Timbuktu Pro Service 4 ('clipboard', version 2). Automatically converts UTF-8+LF text to MacRoman+CR 'TEXT' and PNG images to QuickDraw Extended v2 'PICT'.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "AppleTalk address, NBP name, or IP/hostname."],
                    "text": ["type": "string", "description": "UTF-8 text string to place on the remote Mac's clipboard."],
                    "image_path": ["type": "string", "description": "Optional local PNG or QuickDraw PICT file path to push as 'PICT'."],
                    "image_base64": ["type": "string", "description": "Optional base64-encoded PNG image bytes to push as 'PICT'."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "Transfer timeout in seconds (default 15.0)."],
                ],
                required: ["target"]
            ),
            annotations: [.destructive, .openWorld]
        ), mutating: true) { args, _ in
            MCPValueCodec.result(try await backend.timbuktuClipboardSet(
                target: try reqString(args, "target"),
                text: args["text"]?.stringValue,
                imagePath: args["image_path"]?.stringValue,
                imageBase64: args["image_base64"]?.stringValue,
                transport: decodeOpt(TransportSpec.self, args["transport"]),
                credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                timeoutSeconds: args["timeout_seconds"]?.numericDoubleValue ?? 15.0
            ))
        }
    }

    static func registerGUI(_ ctx: Context) async {
        let backend = ctx.backend

        await ctx.add(Tool(
            name: "gui_get_state",
            description: "Read any slice (or the full MCPInspectable tree) of the LOCAL host AfterTalk desktop app's state: focused window, open Finder/DiskImage windows & selected items, Chooser, active alerts/notices, helper diagnostics, settings, and live services. Requires AfterTalk running with MCP Bridge enabled in Settings -> MCP; inspects the host GUI, not a remote Mac.",
            inputSchema: objSchema(properties: [
                "path": ["type": "string", "description": "Optional JSON-pointer/dotted path (e.g. 'focused', 'windows', 'windows/0/selection', 'chooser', 'settings', 'diagnostics', 'packet_monitor')."],
            ]),
            annotations: [.readOnly, .idempotent, .closedWorld]
        )) { args, _ in
            MCPValueCodec.result(try await backend.guiGetState(path: args["path"]?.stringValue))
        }

        await ctx.add(Tool(
            name: "gui_dispatch",
            description: "Dispatch a generic GUIAction onto the LOCAL host AfterTalk desktop app (open_window, focus_window, close_window, navigate, select, quick_look, refresh, patch_settings, set_view, dismiss_alert, set_main_view, network_map.set_orientation, network_map.select_node, network_map.set_collapsed, network_map.toggle_collapsed, network_map.expand_all, network_map.collapse_all, network_map.open_inspector, network_map.close_inspector, network_map.refresh_inspector, network_map.set_host_icon, network_map.open_icon_picker). Requires AfterTalk running with MCP Bridge enabled; controls the host GUI, not a remote Classic Mac (use ppc_send_event or ana_input for a remote Mac).",
            inputSchema: objSchema(
                properties: [
                    "action": ["type": "string", "enum": [
                        "open_window", "focus_window", "close_window",
                        "navigate", "select", "quick_look", "refresh",
                        "patch_settings", "set_view", "dismiss_alert",
                        "set_main_view", "toggle_compact_mode",
                        "network_map.set_orientation", "network_map.select_node",
                        "network_map.set_collapsed", "network_map.toggle_collapsed",
                        "network_map.expand_all", "network_map.collapse_all",
                        "network_map.open_inspector", "network_map.close_inspector",
                        "network_map.refresh_inspector", "network_map.set_host_icon",
                        "network_map.open_icon_picker",
                        "clipboard_pull", "clipboard_push", "clipboard_type",
                        "remote_send_key", "remote_screenshot", "remote_record_start", "remote_record_stop",
                    ]],
                    "params": ["type": "object"],
                ],
                required: ["action"]
            ),
            annotations: [.nonDestructive, .closedWorld]
        ), mutating: true) { args, _ in
            MCPValueCodec.result(try await backend.guiDispatch(
                action: try reqString(args, "action"),
                params: args["params"]?.objectValue
            ))
        }

        await ctx.add(Tool(
            name: "gui_screenshot",
            description: "Capture a live Platinum window framebuffer from the LOCAL host AfterTalk desktop app as a PNG ImageContent block. Requires AfterTalk running with MCP Bridge enabled. For capturing a REMOTE Classic Mac's display, use ana_screenshot instead.",
            inputSchema: objSchema(properties: [
                "window_id": ["type": "string", "description": "Optional window identifier (omit for currently focused window)."],
            ]),
            annotations: [.readOnly, .idempotent, .closedWorld]
        )) { args, _ in
            let (payload, png) = try await backend.guiScreenshot(windowID: args["window_id"]?.stringValue)
            return MCPValueCodec.result(payload, extraContent: [.image(png, mimeType: "image/png")])
        }
    }
}

/// Shared pure-Swift serializer for the `network_map` subtree exposed by `gui_get_state`
/// and `aftertalk://gui/state/network_map`, keeping the recursive N-level topology schema
/// (`parent_id`, `depth`, `is_collapsible`, `is_collapsed`, `descendant_*_count`,
/// `collapsed_summary`, `is_visible`) identical across GUI and MCP unit tests.
public enum NetworkMapMCPSerializer {
    /// Serializes a ``NetworkMapSnapshot`` and active collapse state into an `MCP.Value` object.
    public static func serialize(
        snapshot: NetworkMapSnapshot,
        viewMode: MainWindowViewMode,
        orientation: NetworkMapOrientation,
        collapsedOverrides: [String: Bool] = [:],
        selectedNodeID: String? = nil,
        inspectorOpen: Bool = false,
        inspectorNodeID: String? = nil,
        inspectorStage: String? = nil,
        inspectorTitle: String? = nil,
        customIconOverrideCount: Int = 0
    ) -> MCP.Value {
        let collapsedIDs = snapshot.resolvedCollapsedNodeIDs(overrides: collapsedOverrides)
        let layout = NetworkMapLayoutEngine.layout(
            snapshot: snapshot,
            orientation: orientation,
            collapsedNodeIDs: collapsedIDs
        )
        let visibleNodeIDs = Set(layout.nodes.map(\.id))

        return .object([
            "view_mode": .string(viewMode.rawValue),
            "orientation": .string(orientation.rawValue),
            "node_count": .int(snapshot.nodes.count),
            "visible_node_count": .int(layout.nodes.count),
            "device_count": .int(snapshot.deviceCount),
            "zone_count": .int(snapshot.zoneCount),
            "max_depth": .int(snapshot.maxDepth),
            "active_fabrics": .array(snapshot.activeFabrics.map { .string($0.rawValue) }),
            "collapsed_node_ids": .array(layout.collapsedNodeIDs.sorted().map { .string($0) }),
            "selected_node_id": selectedNodeID.map { .string($0) } ?? .null,
            "inspector_open": .bool(inspectorOpen),
            "inspector_node_id": inspectorNodeID.map { .string($0) } ?? .null,
            "inspector_stage": inspectorStage.map { .string($0) } ?? .null,
            "inspector_title": inspectorTitle.map { .string($0) } ?? .null,
            "custom_icon_override_count": .int(customIconOverrideCount),
            "nodes": .array(snapshot.nodes.map { n in
                .object([
                    "id": .string(n.id),
                    "parent_id": n.parentID.map { .string($0) } ?? .null,
                    "depth": .int(n.depth),
                    "title": .string(n.title),
                    "kind": .string(n.kind.rawValue),
                    "fabric": .string(n.fabric.rawValue),
                    "downstream_fabric": n.downstreamFabric.map { .string($0.rawValue) } ?? .null,
                    "icon": .string(n.icon.rawValue),
                    "zone": .string(n.zone),
                    "is_hardware_bridge": .bool(n.isHardwareBridge),
                    "is_collapsible": .bool(n.isCollapsible),
                    "is_collapsed": .bool(layout.isNodeCollapsed(n.id)),
                    "default_collapsed": .bool(n.defaultCollapsed),
                    "is_visible": .bool(visibleNodeIDs.contains(n.id)),
                    "descendant_device_count": .int(n.descendantDeviceCount),
                    "descendant_zone_count": .int(n.descendantZoneCount),
                    "descendant_router_count": .int(n.descendantRouterCount),
                    "collapsed_summary": n.collapsedSummary.map { .string($0) } ?? .null,
                    "is_manual_icon_override": .bool(n.isManualIconOverride),
                ])
            }),
        ])
    }
}
#endif
