// ProgramLinkingTools.swift
// AfterTalkMCP
//
// The tools that control programs on a Mac through Program Linking (`ppc_*`, `applescript_run`).

#if !os(WASI)
import Foundation
import MCP

/// `ppc_list_ports`: lists the programs on a Mac that other Macs can link to.
struct PPCListPortsTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.ppcListPorts(
            target: try reqString(args, "target"),
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"])
        ))
    }
}

/// `ppc_get_dictionary`: reads which Apple Events a program understands.
struct PPCGetDictionaryTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let lang = Int16(clamping: args["language"]?.intValue ?? 0)
        return MCPValueCodec.result(try await standalone.ppcGetDictionary(
            target: try reqString(args, "target"),
            portName: try reqString(args, "port_name"),
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            language: lang
        ))
    }
}

/// `ppc_send_event`: sends one Apple Event to a program and returns its reply.
struct PPCSendEventTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.ppcSendEvent(
            target: try reqString(args, "target"),
            portName: try reqString(args, "port_name"),
            eventClass: try reqString(args, "event_class"),
            eventID: try reqString(args, "event_id"),
            parameters: args["parameters"]?.objectValue,
            waitReply: args["wait_reply"]?.boolValue ?? true,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"])
        ))
    }
}

/// `ppc_clipboard_get`: reads a Mac's clipboard.
struct PPCClipboardGetTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let (payload, image) = try await standalone.ppcClipboardGet(
            target: try reqString(args, "target"),
            portName: args["port_name"]?.stringValue,
            requestedType: args["requested_type"]?.stringValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 15.0)
        )
        return MCPValueCodec.result(payload, extraContent: image.map { [$0] } ?? [])
    }
}

/// `ppc_clipboard_set`: puts text or a picture on a Mac's clipboard.
struct PPCClipboardSetTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.ppcClipboardSet(
            target: try reqString(args, "target"),
            portName: args["port_name"]?.stringValue,
            text: args["text"]?.stringValue,
            imagePath: args["image_path"]?.stringValue,
            imageBase64: args["image_base64"]?.stringValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 15.0)
        ))
    }
}

/// `applescript_run`: runs an AppleScript here that controls programs on a Mac, or only checks its syntax.
struct AppleScriptRunTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool {
        !(args["check_only"]?.boolValue ?? false)
    }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.applescriptRun(
            script: try reqString(args, "script"),
            defaultTarget: args["default_target"]?.stringValue,
            zone: args["zone"]?.stringValue,
            checkOnly: args["check_only"]?.boolValue ?? false,
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 30.0),
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"])
        ))
    }
}
#endif
