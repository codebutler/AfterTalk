// ClassicMacFileTools.swift
// AfterTalkMCP
//
// The tools that read and convert classic Mac files (`mac_*`), on this computer or on a server.

#if !os(WASI)
import ClassicMacArchives
import Foundation
import MCP

/// `mac_metadata`: finds out or sets a file's type and creator, or asks a server's desktop database.
struct MacMetadataTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "mac_metadata",
            description: "Detect Classic Mac Type/Creator (FileTypeDetector), set Type/Creator on a file, or query an AFP volume Desktop Database (DTDB). Works offline on local files/disk images/archives, or over an active AFP session.",
            inputSchema: objSchema(
                properties: [
                    "action": ["type": "string", "enum": ["detect_type", "set_type_creator", "query_dtdb"]],
                    "target": fileTargetSchema(),
                    "session_id": ["type": "string"],
                    "volume": ["type": "string"],
                    "path": ["type": "string"],
                    "file_type": ["type": "string"],
                    "creator": ["type": "string"],
                ],
                required: ["action"]
            ),
            annotations: [.openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool {
        args["action"]?.stringValue?.lowercased() == "set_type_creator"
    }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let action = try reqString(args, "action")
        let target = try resolveFileTargetArg(args, allowRootDefault: action == "query_dtdb")
        return MCPValueCodec.result(try await standalone.macMetadata(
            action: action,
            target: target,
            fileType: args["file_type"]?.stringValue,
            creator: args["creator"]?.stringValue
        ))
    }
}

/// `mac_list_resources`: lists the resources of a file.
struct MacListResourcesTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "mac_list_resources",
            description: "List Classic Mac resource fork types, IDs, names, and byte lengths from any FileTarget (AFP, local, disk_image, or archive; streams AFP resource maps without downloading the full fork). Useful for inspecting 'vers', 'cfrg', 'CODE', 'PICT', 'snd ', and icon resources to check app architecture (68k vs PowerPC) or version before deploying.",
            inputSchema: objSchema(properties: [
                "target": fileTargetSchema(),
                "session_id": ["type": "string"],
                "volume": ["type": "string"],
                "path": ["type": "string"],
                "resource_type": ["type": "string", "description": "Optional 4-character resource type filter (e.g. 'vers', 'PICT', 'snd ', 'icl8')."],
            ]),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let target = try resolveFileTargetArg(args)
        return MCPValueCodec.result(try await standalone.listResources(
            target: target,
            resourceType: args["resource_type"]?.stringValue
        ))
    }
}

/// `mac_read_resource`: reads one resource and decodes it.
struct MacReadResourceTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "mac_read_resource",
            description: "Read and decode a specific Classic Mac resource (type + ID) from any FileTarget (AFP, local, disk_image, or archive): decodes DLOG/DITL, ALRT, WIND, MENU/MBAR, CURS/crsr, PAT /ppat, cicn, NFNT/FONT, clut/pltt, vers, STR /STR#, BNDL/FREF, SIZE, cfrg, styl, and TEXT; disassembles Motorola 68K CODE/DRVR/WDEF/CDEF/MDEF/LDEF/INIT/cdev with Classic Mac A-line trap annotations; renders PICT/icons/cicn/CURS/PAT /NFNT to PNG ImageContent; and decodes Macintosh snd resources to WAV AudioContent.",
            inputSchema: objSchema(
                properties: [
                    "target": fileTargetSchema(),
                    "session_id": ["type": "string"],
                    "volume": ["type": "string"],
                    "path": ["type": "string"],
                    "resource_type": ["type": "string", "description": "4-character resource type (e.g. 'DLOG', 'DITL', 'CODE', 'DRVR', 'vers', 'SIZE', 'cfrg', 'PICT', 'snd ', 'cicn', 'CURS', 'clut')."],
                    "resource_id": ["type": "integer"],
                    "format": ["type": "string", "enum": ["auto", "disasm", "text", "hex", "base64", "media"]],
                ],
                required: ["resource_type", "resource_id"]
            ),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let target = try resolveFileTargetArg(args)
        let rType = try reqString(args, "resource_type")
        guard let idInt = args["resource_id"]?.intValue,
              idInt >= Int(Int16.min), idInt <= Int(Int16.max) else {
            throw AfterTalkMCPError.invalidArgument("'resource_id' must be a valid Int16.")
        }
        let (payload, media) = try await standalone.readResource(
            target: target,
            resourceType: rType,
            resourceID: Int16(idInt),
            format: args["format"]?.stringValue ?? "auto"
        )
        return MCPValueCodec.result(payload, extraContent: media)
    }
}

/// `mac_get_icon`: returns a file's icon as a picture.
struct MacGetIconTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "mac_get_icon",
            description: "Extract a Classic Mac file's custom resource icon or AFP Desktop DB icon (ICN#/icl4/icl8/ics#/ics4/ics8) from any FileTarget and return it as an inline PNG ImageContent block.",
            inputSchema: objSchema(properties: [
                "target": fileTargetSchema(),
                "session_id": ["type": "string"],
                "volume": ["type": "string"],
                "path": ["type": "string"],
                "creator": ["type": "string"],
                "file_type": ["type": "string"],
                "size": ["type": "integer", "enum": [16, 32]],
            ]),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let target = try? resolveFileTargetArg(args)
        let (payload, pngData) = try await standalone.getIcon(
            target: target,
            sessionID: args["session_id"]?.stringValue,
            volume: args["volume"]?.stringValue,
            creator: args["creator"]?.stringValue,
            fileType: args["file_type"]?.stringValue,
            size: args["size"]?.intValue ?? 32
        )
        return MCPValueCodec.result(payload, png: pngData)
    }
}

/// `mac_encode_archive`: packs a file as MacBinary, BinHex or a zip that keeps both forks.
struct MacEncodeArchiveTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "mac_encode_archive",
            description: "Export any Classic Mac FileTarget (preserving data fork, resource fork, and FinderInfo) to a local MacBinary (.bin, v1/v2/v3), BinHex 4.0 (.hqx), or lossless macOS .zip (__MACOSX AppleDouble) archive on the host. No remote Mac required for local/disk_image/archive sources.",
            inputSchema: objSchema(
                properties: [
                    "source": fileTargetSchema(),
                    "output_local_path": ["type": "string"],
                    "format": ["type": "string", "enum": ["macbinary", "binhex", "maczip"]],
                    "macbinary_version": ["type": "integer", "enum": [1, 2, 3], "description": "MacBinary header version (default 3)."],
                    "overwrite": ["type": "boolean", "description": "Replace an existing file at output_local_path (default false: the export fails)."],
                ],
                required: ["source", "output_local_path", "format"]
            ),
            annotations: [.destructive, .closedWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        guard let src = try decodeOpt(FileTarget.self, args["source"]) else {
            throw AfterTalkMCPError.invalidArgument("'source' must be a valid FileTarget.")
        }
        return MCPValueCodec.result(try await standalone.encodeArchive(
            source: src,
            outputLocalPath: try reqString(args, "output_local_path"),
            format: try reqString(args, "format"),
            macBinaryVersion: args["macbinary_version"]?.intValue,
            overwrite: args["overwrite"]?.boolValue ?? false
        ))
    }
}

/// `mac_unpack_archive`: unpacks an archive and the archives inside it.
struct MacUnpackArchiveTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "mac_unpack_archive",
            description: "Recursively unpack nested Classic Mac archives (.hqx BinHex 4 -> .bin MacBinary -> .sit StuffIt Classic/5 -> .zip -> .dsk/.img/.smi HFS/Disk Copy/NDIF disk images) with depth and bomb guards while preserving 100% of data forks, resource forks, 32-byte FinderInfo, and timestamps. Omit 'destination' (or pass dry_run=true) for read-only inspection; pass an 'afp' or 'local' FileTarget destination to upload or extract the unpacked tree directly.",
            inputSchema: objSchema(
                properties: [
                    "source": fileTargetSchema(),
                    "destination": fileTargetSchema(),
                    "max_depth": ["type": "integer", "description": "Maximum nested archive layers to peel (default 4)."],
                    "max_total_bytes": ["type": "integer", "description": "Maximum cumulative unpacked byte limit (default 268435456 = 256 MiB, which is also the most for a dry run)."],
                    "max_file_count": ["type": "integer", "description": "Maximum total file and folder entries (default 4096, which is also the most for a dry run)."],
                    "unpack_disk_images": ["type": "boolean", "description": "Peel embedded HFS/DC42/NDIF/APM disk images (default true)."],
                    "unpack_zip": ["type": "boolean", "description": "Peel embedded .zip archives (default true)."],
                    "strict_depth": ["type": "boolean", "description": "Fail instead of keeping inner archives as leaves when max_depth is reached (default false)."],
                    "dry_run": ["type": "boolean", "description": "Inspect and return layer chain + file tree without writing (default true if destination omitted)."],
                    "wrap_multiple_roots": ["type": "boolean", "description": "Wrap multi-root outputs in a '<Archive> Folder' directory (default true)."],
                    "create_parents": ["type": "boolean", "description": "Create missing parent folders on AFP destination (default true)."],
                ],
                required: ["source"]
            ),
            annotations: [.openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool {
        // Some clients send null for what they leave out.
        args["destination"].map { !$0.isNull } == true && args["dry_run"]?.boolValue != true
    }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        guard let src = try decodeOpt(FileTarget.self, args["source"]) else {
            throw AfterTalkMCPError.invalidArgument("'source' must be a valid FileTarget.")
        }
        let dst = try decodeOpt(FileTarget.self, args["destination"])
        let dryRun = args["dry_run"]?.boolValue ?? (dst == nil)
        let maxDepth = args["max_depth"]?.intValue ?? 4
        let maxBytes = args["max_total_bytes"]?.intValue.map(Int64.init)
            ?? ClassicMacUnpackOptions.defaultOptions.maxTotalBytes
        let maxFiles = args["max_file_count"]?.intValue ?? ClassicMacUnpackOptions.defaultOptions.maxFileCount
        return MCPValueCodec.result(try await standalone.unpackArchive(
            source: src,
            destination: dst,
            maxDepth: maxDepth,
            maxTotalBytes: maxBytes,
            maxFileCount: maxFiles,
            unpackDiskImages: args["unpack_disk_images"]?.boolValue ?? true,
            unpackZip: args["unpack_zip"]?.boolValue ?? true,
            strictDepth: args["strict_depth"]?.boolValue ?? false,
            dryRun: dryRun,
            wrapMultipleRoots: args["wrap_multiple_roots"]?.boolValue ?? true,
            createParents: args["create_parents"]?.boolValue ?? true
        ))
    }
}

/// `mac_decode_media`: reads MacPaint, HyperCard and PICT documents.
struct MacDecodeMediaTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "mac_decode_media",
            description: "Decode and inspect Classic Macintosh media documents from any FileTarget (AFP, local, disk_image, or archive): MacPaint ('PNTG', 576x720 PackBits bitmap), HyperCard 1.x/2.x stacks ('STAK', WOBA bitmaps, cards, backgrounds, fields, buttons, and HyperTalk scripts), and QuickDraw PICT files. Returns structured metadata/scripts plus an inline rendered PNG ImageContent block.",
            inputSchema: objSchema(properties: [
                "target": fileTargetSchema(),
                "session_id": ["type": "string"],
                "volume": ["type": "string"],
                "path": ["type": "string"],
                "format": ["type": "string", "enum": ["auto", "macpaint", "hypercard", "pict"], "description": "Media decoder to apply (default 'auto')."],
                "card_index": ["type": "integer", "description": "1-based card index to render for HyperCard stacks (default 1)."],
                "include_scripts": ["type": "boolean", "description": "Include all HyperTalk scripts in structured output for HyperCard stacks (default true)."],
                "include_image": ["type": "boolean", "description": "Include rendered PNG ImageContent block (default true)."],
                "include_part_overlays": ["type": "boolean", "description": "Include field/button visual overlays on rendered HyperCard card PNG (default true)."],
            ]),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let target = try resolveFileTargetArg(args)
        let (payload, media) = try await standalone.decodeMedia(
            target: target,
            format: args["format"]?.stringValue ?? "auto",
            cardIndex: args["card_index"]?.intValue ?? 1,
            includeScripts: args["include_scripts"]?.boolValue ?? true,
            includeImage: args["include_image"]?.boolValue ?? true,
            includePartOverlays: args["include_part_overlays"]?.boolValue ?? true
        )
        return MCPValueCodec.result(payload, extraContent: media)
    }
}
#endif
