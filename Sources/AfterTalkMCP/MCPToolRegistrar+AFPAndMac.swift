// MCPToolRegistrar+AFPAndMac.swift
// AfterTalkMCP
//
// Registers AFP client (`afp_*`, including `afp_change_password`) and Classic Mac
// metadata, resource fork, icon, and archive (`mac_*`) tools under the `core` profile.

#if !os(WASI)
import AfterTalkDaemon
import Foundation
import ClassicMacArchives
import MCP

extension MCPToolRegistrar {
    static func registerAFPAndMac(_ ctx: Context) async {
        let backend = ctx.backend
        let standalone = ctx.standalone

        await ctx.add(Tool(
            name: "afp_connect",
            description: "Connect and authenticate an AFP file-sharing session (reusing saved/Keychain credentials or an existing AfterTalk session) and optionally open an initial volume. Remote Mac requirement: built-in Personal File Sharing enabled (Control Panels -> Sharing Setup / File Sharing; check 'Enable File Sharing clients to connect over TCP/IP' on Mac OS 9 for TCP port 548) or AppleShare / AppleShare IP Server / Netatalk running. No third-party guest software needed.",
            inputSchema: objSchema(properties: [
                "saved_server": ["type": "string", "description": "Saved server name or key from SavedServerStore (uses Keychain credentials automatically)."],
                "transport": transportSchema(),
                "credentials": credentialSchema(),
                "volume": ["type": "string", "description": "Optional volume name to open immediately."],
                "read_only": ["type": "boolean", "description": "Open session read-only."],
                "open_in_gui": ["type": "boolean", "description": "When attached to the AfterTalk desktop app, also open a Platinum Finder window for the volume."],
                "uam": ["type": "string", "description": "Optional explicit UAM override ('guest', 'cleartext', 'randnum', '2-way-randnum', 'dhcast128', 'dhx2'). An unencrypted password is sent only with 'cleartext' or credentials.allow_cleartext_password."],
            ]),
            annotations: [.nonDestructive, .openWorld]
        )) { args, _ in
            let val = try await backend.connectAFP(
                savedServer: args["saved_server"]?.stringValue,
                transport: try decodeOpt(TransportSpec.self, args["transport"]),
                credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
                volume: args["volume"]?.stringValue,
                readOnly: args["read_only"]?.boolValue,
                openInGUI: args["open_in_gui"]?.boolValue ?? false,
                uam: args["uam"]?.stringValue
            )
            return MCPValueCodec.result(val)
        }

        await ctx.add(Tool(
            name: "afp_change_password",
            description: "Change a registered user's AFP password via FPChangePassword (0x24) over TCP/DSI or AppleTalk (including forced -5041/-5042/-5045 expired-password logins). Reads old and new passwords from host environment variables (default AFTERTALK_PASSWORD and AFTERTALK_NEW_PASSWORD) so credentials never enter tool arguments.",
            inputSchema: objSchema(
                properties: [
                    "saved_server": ["type": "string", "description": "Saved server name or key."],
                    "transport": transportSchema(),
                    "username": ["type": "string", "description": "AFP username whose password will be changed."],
                    "old_password_env": ["type": "string", "description": "Environment variable holding current password (default 'AFTERTALK_PASSWORD'). The name must begin with AFTERTALK_."],
                    "new_password_env": ["type": "string", "description": "Environment variable holding new password (default 'AFTERTALK_NEW_PASSWORD'). The name must begin with AFTERTALK_."],
                    "uam": ["type": "string", "description": "Optional UAM override ('DHCAST128', 'Randnum Exchange', 'cleartext'). An unencrypted password is sent only with 'cleartext'."],
                ],
                required: ["username"]
            ),
            annotations: [.destructive, .openWorld]
        ), mutating: true) { args, _ in
            let val = try await standalone.changeAFPPassword(
                savedServer: args["saved_server"]?.stringValue,
                transport: try decodeOpt(TransportSpec.self, args["transport"]),
                username: try reqString(args, "username"),
                oldPasswordEnv: args["old_password_env"]?.stringValue,
                newPasswordEnv: args["new_password_env"]?.stringValue,
                uam: args["uam"]?.stringValue
            )
            return MCPValueCodec.result(val)
        }

        await ctx.add(Tool(
            name: "afp_disconnect",
            description: "Close open volumes and cleanly disconnect an active AFP session (CloseSess). Always disconnect before asking a Classic Mac to turn off File Sharing or install AppleShare IP.",
            inputSchema: objSchema(
                properties: ["session_id": ["type": "string"]],
                required: ["session_id"]
            ),
            annotations: [.nonDestructive, .idempotent, .closedWorld]
        )) { args, _ in
            MCPValueCodec.result(try await standalone.disconnectAFP(sessionID: try reqString(args, "session_id")))
        }

        await ctx.add(Tool(
            name: "afp_volumes",
            description: "List, open, close, or inspect volume statistics (capacity/free bytes) on an active AFP session opened with afp_connect.",
            inputSchema: objSchema(
                properties: [
                    "session_id": ["type": "string"],
                    "action": ["type": "string", "enum": ["list", "open", "close", "stats"]],
                    "volume": ["type": "string"],
                    "volume_password_env": ["type": "string", "description": "Environment variable holding the volume password. The name must begin with AFTERTALK_."],
                ],
                required: ["session_id", "action"]
            ),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let val = try await standalone.manageVolumes(
                sessionID: try reqString(args, "session_id"),
                action: try reqString(args, "action"),
                volume: args["volume"]?.stringValue,
                volumePasswordEnv: args["volume_password_env"]?.stringValue
            )
            return MCPValueCodec.result(val)
        }

        await ctx.add(Tool(
            name: "afp_ls",
            description: "List entries in an AFP folder (requires active afp_connect session), local host directory, local HFS/NDIF disk image (.dsk/.img/.smi/.iso — no remote Mac needed), or Classic Mac archive (.sit/.bin/.hqx) using unified FileTarget. Accepts both '/' and HFS ':' path separators. In a '/' path, write a '/' that is part of a name as ':' (e.g. '/Reports/May 1:2' for 'May 1/2').",
            inputSchema: objSchema(properties: [
                "target": fileTargetSchema(),
                "session_id": ["type": "string", "description": "Shorthand for FileTarget(kind:'afp')."],
                "volume": ["type": "string"],
                "path": ["type": "string"],
                "include_hidden": ["type": "boolean"],
            ]),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let target = try resolveFileTargetArg(args)
            return MCPValueCodec.result(try await standalone.listFiles(
                target: target,
                includeHidden: args["include_hidden"]?.boolValue ?? false
            ))
        }

        await ctx.add(Tool(
            name: "afp_stat",
            description: "Get full metadata, data/resource fork sizes, HFS Type/Creator, FinderInfo flags, dates, and optional recursive directory size for any FileTarget (active AFP session, local file, HFS disk image, or Classic Mac archive).",
            inputSchema: objSchema(properties: [
                "target": fileTargetSchema(),
                "session_id": ["type": "string"],
                "volume": ["type": "string"],
                "path": ["type": "string"],
                "include_recursive_size": ["type": "boolean"],
            ]),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let target = try resolveFileTargetArg(args)
            return MCPValueCodec.result(try await standalone.statFile(
                target: target,
                includeRecursiveSize: args["include_recursive_size"]?.boolValue ?? false
            ))
        }

        await ctx.add(Tool(
            name: "afp_read_file",
            description: "Read data or resource fork bytes from any FileTarget (active AFP session, local file, HFS disk image, or Classic Mac archive) with automatic MacRoman + CR conversion for TEXT files. Works offline on local disk images and archives without any remote Mac.",
            inputSchema: objSchema(properties: [
                "target": fileTargetSchema(),
                "session_id": ["type": "string"],
                "volume": ["type": "string"],
                "path": ["type": "string"],
                "fork": ["type": "string", "enum": ["data", "resource"]],
                "encoding": ["type": "string", "enum": ["auto", "macroman", "utf8", "base64"]],
                "offset": ["type": "integer"],
                "length": ["type": "integer"],
            ]),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let target = try resolveFileTargetArg(args)
            return MCPValueCodec.result(try await standalone.readFile(
                target: target,
                fork: args["fork"]?.stringValue ?? "data",
                encoding: args["encoding"]?.stringValue ?? "auto",
                offset: args["offset"]?.intValue,
                length: args["length"]?.intValue
            ))
        }

        await ctx.add(Tool(
            name: "afp_write_file",
            description: "Create or overwrite a remote AFP file's data fork (auto-converting UTF-8/LF -> MacRoman/CR for TEXT), optional Type/Creator, and optional create_parents auto-mkdir. Overwriting keeps the file's resource fork, and its Type/Creator unless given. Requires an active writable AFP session (afp_connect). For dual-fork apps, Disk Copy images, or extracting from archives/ISOs, use afp_transfer instead.",
            inputSchema: objSchema(
                properties: [
                    "session_id": ["type": "string"],
                    "volume": ["type": "string"],
                    "path": ["type": "string"],
                    "content": ["type": "string"],
                    "encoding": ["type": "string", "enum": ["macroman", "utf8", "base64"]],
                    "file_type": ["type": "string"],
                    "creator": ["type": "string"],
                    "overwrite": ["type": "boolean"],
                    "create_parents": ["type": "boolean"],
                ],
                required: ["session_id", "path", "content"]
            ),
            annotations: [.destructive, .openWorld]
        ), mutating: true) { args, _ in
            MCPValueCodec.result(try await standalone.writeFile(
                sessionID: try reqString(args, "session_id"),
                volume: args["volume"]?.stringValue,
                path: try reqString(args, "path"),
                content: try reqString(args, "content", allowingEmpty: true),
                encoding: args["encoding"]?.stringValue ?? "macroman",
                fileType: args["file_type"]?.stringValue,
                creator: args["creator"]?.stringValue,
                overwrite: args["overwrite"]?.boolValue ?? false,
                createParents: args["create_parents"]?.boolValue ?? false
            ))
        }

        await ctx.add(Tool(
            name: "afp_transfer",
            description: "Dual-fork + FinderInfo copy/upload/download/extract between any two FileTargets (local <-> AFP, or extract directly from .sit/.hqx/.bin/.dsk/.img/.iso straight onto a Classic Mac AFP volume without host unpacking!). Streams live MCP notifications/progress (when _meta.progressToken is supplied) and updates the subscribable aftertalk://transfers resource with live byte counts and throughput. Remote AFP destinations require an active writable afp_connect session (built-in File Sharing or AppleShare on the Classic Mac). Pair with ppc_send_event or ana_input to launch uploaded installers/apps.",
            inputSchema: objSchema(
                properties: [
                    "source": fileTargetSchema(),
                    "destination": fileTargetSchema(),
                    "preserve_metadata": ["type": "boolean"],
                    "overwrite": ["type": "boolean", "description": "Replace an existing destination file (default false: the transfer fails)."],
                    "create_parents": ["type": "boolean"],
                    "clear_has_been_inited": ["type": "boolean", "description": "Clear kHasBeenInited on uploaded APPL files so Classic Finder auto-registers BNDL/icons (default true)."],
                ],
                required: ["source", "destination"]
            ),
            annotations: [.destructive, .openWorld]
        ), mutating: true) { args, handlerCtx in
            guard let srcVal = args["source"], let dstVal = args["destination"],
                  let src = try decodeOpt(FileTarget.self, srcVal),
                  let dst = try decodeOpt(FileTarget.self, dstVal) else {
                throw AfterTalkMCPError.invalidArgument("'source' and 'destination' must be valid FileTarget objects.")
            }
            let reporter: MCPProgressReporter = { progress, total, message in
                try? await handlerCtx.reportProgress(progress, total: total, message: message)
            }
            return MCPValueCodec.result(try await standalone.transferFile(
                source: src,
                destination: dst,
                preserveMetadata: args["preserve_metadata"]?.boolValue ?? true,
                overwrite: args["overwrite"]?.boolValue ?? false,
                createParents: args["create_parents"]?.boolValue ?? true,
                clearHasBeenInited: args["clear_has_been_inited"]?.boolValue ?? true,
                progress: reporter
            ))
        }

        await ctx.add(Tool(
            name: "afp_manage_entry",
            description: "Create folder (mkdir), rename, move, copy, or delete (optionally recursive) on an active writable AFP session (afp_connect).",
            inputSchema: objSchema(
                properties: [
                    "session_id": ["type": "string"],
                    "action": ["type": "string", "enum": ["mkdir", "rename", "move", "copy", "delete"]],
                    "path": ["type": "string"],
                    "destination": ["type": "string", "description": "For rename: the new name, and the item stays in its folder. For move and copy: the full path on the volume, with the item's new name at the end, e.g. '/Archive/Old Report'."],
                    "volume": ["type": "string"],
                    "recursive": ["type": "boolean"],
                ],
                required: ["session_id", "action", "path"]
            ),
            annotations: [.destructive, .openWorld]
        ), mutating: true) { args, _ in
            MCPValueCodec.result(try await standalone.manageEntry(
                sessionID: try reqString(args, "session_id"),
                action: try reqString(args, "action"),
                path: try reqString(args, "path"),
                destination: args["destination"]?.stringValue,
                volume: args["volume"]?.stringValue,
                recursive: args["recursive"]?.boolValue ?? false
            ))
        }

        await ctx.add(Tool(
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
        ), isMutating: { args in
            args["action"]?.stringValue?.lowercased() == "set_type_creator"
        }) { args, _ in
            let action = try reqString(args, "action")
            let target = try resolveFileTargetArg(args, allowRootDefault: action == "query_dtdb")
            return MCPValueCodec.result(try await standalone.macMetadata(
                action: action,
                target: target,
                fileType: args["file_type"]?.stringValue,
                creator: args["creator"]?.stringValue
            ))
        }

        await ctx.add(Tool(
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
        )) { args, _ in
            let target = try resolveFileTargetArg(args)
            return MCPValueCodec.result(try await standalone.listResources(
                target: target,
                resourceType: args["resource_type"]?.stringValue
            ))
        }

        await ctx.add(Tool(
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
        )) { args, _ in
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

        await ctx.add(Tool(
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
        )) { args, _ in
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

        await ctx.add(Tool(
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
        ), mutating: true) { args, _ in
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

        await ctx.add(Tool(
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
        ), isMutating: { args in
            args["destination"] != nil && args["dry_run"]?.boolValue != true
        }) { args, _ in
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

        await ctx.add(Tool(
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
        )) { args, _ in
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
}
#endif
