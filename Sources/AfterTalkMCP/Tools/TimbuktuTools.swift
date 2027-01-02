// TimbuktuTools.swift
// AfterTalkMCP
//
// The tools that control a Mac through Timbuktu Pro (`timbuktu_*`).

#if !os(WASI)
import Foundation
import MCP

/// `timbuktu_discover`: finds Macs that run Timbuktu Pro.
struct TimbuktuDiscoverTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "timbuktu_discover",
            description: "Discover Classic Macs running Farallon / Netopia Timbuktu Pro (including pre-ANA System 7.5.5 / 7.6.1 hosts) via AppleTalk NBP ('Timbuktu Host', 'Timbuktu Host Windows', 'Timbuktu').",
            inputSchema: objSchema(properties: [
                "transport": transportSchema(),
                "zone": ["type": "string", "description": "AppleTalk zone for NBP lookup (default '*')."],
                "timeout_seconds": ["type": "number", "description": "Discovery timeout in seconds (default 2.5)."],
            ]),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.timbuktuDiscover(
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            zone: args["zone"]?.stringValue,
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 2.5)
        ))
    }
}

/// `timbuktu_info`: reads a Timbuktu host's name, version and what guests may do.
struct TimbuktuInfoTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.timbuktuInfo(
            target: try reqString(args, "target"),
            service: args["service"]?.stringValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 5.0)
        ))
    }
}

/// `timbuktu_screenshot`: takes a picture of a Mac's screen.
struct TimbuktuScreenshotTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "timbuktu_screenshot",
            description: "Capture a live screen observation frame from a Classic Mac running Timbuktu Pro over AppleTalk ADSP or TCP/IP (decoding native QDP 1/4/8/16/32-bit QuickDraw streams) and return geometry metadata plus an inline PNG image.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "AppleTalk address, NBP name, or IP/hostname."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "settle_ms": ["type": "integer", "description": "Wait duration in ms for trailing QDP paint bands (default 600, from 50 to 5000)."],
                    "timeout_seconds": ["type": "number", "description": "Session & capture timeout in seconds (default 8.0)."],
                ],
                required: ["target"]
            ),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let (payload, png) = try await standalone.timbuktuScreenshot(
            target: try reqString(args, "target"),
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            settleMilliseconds: args["settle_ms"]?.intValue,
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 8.0)
        )
        return MCPValueCodec.result(payload, png: png)
    }
}

/// `timbuktu_input`: moves the mouse, clicks or types on a Mac.
struct TimbuktuInputTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "timbuktu_input",
            description: "Inject Timbuktu Pro Control-mode mouse (move, click, double_click) or keyboard (key, type) events into a remote Classic Mac (including special Classic Mac combos like cmd+shift+3, cmd+shift+4, cmd+opt+esc, cmd+power, cmd+tab, f1-f15, help, clear, del), optionally capturing an updated inline PNG screenshot. If the input was sent but no screenshot could be taken, the answer has 'screenshot_error'.",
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
                    "settle_ms": ["type": "integer", "description": "Post-input settle delay in ms before screenshot (default 400, from 50 to 5000)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "timeout_seconds": ["type": "number", "description": "Session timeout in seconds (default 8.0)."],
                ],
                required: ["target", "action"]
            ),
            annotations: [.destructive, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let mods = args["modifiers"]?.arrayValue?.compactMap(\.stringValue)
        let (payload, png) = try await standalone.timbuktuInput(
            target: try reqString(args, "target"),
            action: try reqString(args, "action"),
            x: args["x"]?.intValue,
            y: args["y"]?.intValue,
            key: args["key"]?.stringValue,
            text: args["text"]?.stringValue,
            modifiers: mods,
            captureScreenshot: args["capture_screenshot"]?.boolValue ?? false,
            settleMilliseconds: args["settle_ms"]?.intValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 8.0)
        )
        return MCPValueCodec.result(payload, png: png)
    }
}

/// `timbuktu_flashnote`: sends a FlashNote message, with files if wanted.
struct TimbuktuFlashNoteTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.timbuktuFlashNote(
            target: try reqString(args, "target"),
            message: try reqString(args, "message"),
            attachments: args["attachments"]?.arrayValue?.compactMap(\.stringValue),
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 10.0)
        ))
    }
}

/// `timbuktu_clipboard_get`: reads a Mac's clipboard.
struct TimbuktuClipboardGetTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let (payload, image) = try await standalone.timbuktuClipboardGet(
            target: try reqString(args, "target"),
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 15.0)
        )
        return MCPValueCodec.result(payload, extraContent: image.map { [$0] } ?? [])
    }
}

/// `timbuktu_clipboard_set`: puts text or a picture on a Mac's clipboard.
struct TimbuktuClipboardSetTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.timbuktuClipboardSet(
            target: try reqString(args, "target"),
            text: args["text"]?.stringValue,
            imagePath: args["image_path"]?.stringValue,
            imageBase64: args["image_base64"]?.stringValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 15.0)
        ))
    }
}
#endif
