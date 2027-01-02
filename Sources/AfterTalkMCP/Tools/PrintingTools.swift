// PrintingTools.swift
// AfterTalkMCP
//
// The tools that print on AppleTalk printers (`print_*`).

#if !os(WASI)
import Foundation
import MCP

/// `print_printers`: finds printers and asks for their state.
struct PrintPrintersTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "print_printers",
            description: "Discover AppleTalk printers (LaserWriter, ImageWriter II, ImageWriter LQ, DeskWriter, EPSON Stylus, Color StyleWriter / GrayShare) via NBP and query live PAP status, or query one specific printer, plus list local CUPS printers.",
            inputSchema: objSchema(properties: [
                "printer": ["type": "string", "description": "Optional specific printer NBP name or net.node.socket."],
                "transport": transportSchema(),
                "zone": ["type": "string"],
                "printer_types": ["type": "array", "items": ["type": "string"], "description": "Optional filter (default: all classic printer families)."],
                "query_status": ["type": "boolean"],
            ]),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.queryPrinters(
            printer: args["printer"]?.stringValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            zone: args["zone"]?.stringValue,
            printerTypes: args["printer_types"]?.arrayValue?.compactMap(\.stringValue),
            queryStatus: args["query_status"]?.boolValue ?? true
        ))
    }
}

/// `print_send`: prints a file or a text.
struct PrintSendTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "print_send",
            description: "Send a local file (.ps, .pdf, .txt, .png, .jpg, or raw printer stream), inline text, or PostScript payload to a LaserWriter, ImageWriter II/LQ, DeskWriter, EPSON Stylus, Color StyleWriter 4100, 4500 or 6500, or a Mac-shared StyleWriter, LaserWriter 300, EPSON SC 880 or Canon BJC-4550. Only a LaserWriter takes PostScript and PDF.",
            inputSchema: objSchema(
                properties: [
                    "printer": ["type": "string"],
                    "local_path": ["type": "string"],
                    "text_content": ["type": "string"],
                    "postscript_content": ["type": "string"],
                    "printer_type": ["type": "string", "enum": ["laserwriter", "imagewriter", "lq", "deskwriter", "stylewriter", "epson", "sc880", "bjc4550", "csw4500", "csw6500", "lw300"]],
                    "color": ["type": "boolean", "description": "Enable 4-color CMYK ribbon/ink encoding for ImageWriter II/LQ, DeskWriter or EPSON Stylus, or color for a Color StyleWriter or a color LaserWriter (default false)."],
                    "transport": transportSchema(),
                    "zone": ["type": "string"],
                ],
                required: ["printer"]
            ),
            annotations: [.nonDestructive, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.sendPrintJob(
            printer: try reqString(args, "printer"),
            localPath: args["local_path"]?.stringValue,
            textContent: args["text_content"]?.stringValue,
            postscriptContent: args["postscript_content"]?.stringValue,
            printerType: args["printer_type"]?.stringValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            zone: args["zone"]?.stringValue,
            color: args["color"]?.boolValue ?? false
        ))
    }
}

/// `print_utility`: reads and changes a LaserWriter's settings, as Apple's LaserWriter Utility does.
struct PrintUtilityTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "print_utility",
            description: "Run LaserWriter Utility diagnostics and administration over AppleTalk PAP: info (product/PS version/page count/VM/startup page/status), fonts (list installed ROM/disk fonts), startup_page (query or enable/disable), rename (NBP name up to 31 MacRoman bytes), download_font (.pfa/.pfb/Classic Mac LWFN to RAM or disk), or exec (PostScript console snippet).",
            inputSchema: objSchema(
                properties: [
                    "printer": ["type": "string", "description": "LaserWriter NBP name or AppleTalk net.node.socket address."],
                    "action": ["type": "string", "enum": ["info", "fonts", "startup_page", "rename", "download_font", "exec"]],
                    "params": ["type": "object", "description": "Action parameters: startup_page {enabled?, password?}, rename {new_name, password?}, download_font {local_path, destination?: 'ram'|'disk', password?}, exec {postscript}."],
                    "transport": transportSchema(),
                    "zone": ["type": "string"],
                ],
                required: ["printer", "action"]
            ),
            annotations: [.openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool {
        let action = args["action"]?.stringValue?.lowercased() ?? ""
        if action == "info" || action == "fonts" { return false }
        if action == "startup_page", args["params"]?.objectValue?["enabled"] == nil { return false }
        return true
    }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.laserWriterUtility(
            printer: try reqString(args, "printer"),
            action: try reqString(args, "action"),
            params: args["params"]?.objectValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            zone: args["zone"]?.stringValue
        ))
    }
}
#endif
