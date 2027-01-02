// AFPTools.swift
// AfterTalkMCP
//
// The tools that work with AppleShare file servers (`afp_*`). Those that take a ``FileTarget`` also read local files,
// disk images and archives.

#if !os(WASI)
import Foundation
import MCP

/// `afp_connect`: signs in to a file server and opens a session for the other tools.
struct AFPConnectTool: MCPToolHandler {
    let backend: any AfterTalkMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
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
}

/// `afp_change_password`: changes a user's password on a file server.
struct AFPChangePasswordTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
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
}

/// `afp_disconnect`: ends a session.
struct AFPDisconnectTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "afp_disconnect",
            description: "Close open volumes and cleanly disconnect an active AFP session (CloseSess). Always disconnect before asking a Classic Mac to turn off File Sharing or install AppleShare IP.",
            inputSchema: objSchema(
                properties: ["session_id": ["type": "string"]],
                required: ["session_id"]
            ),
            annotations: [.nonDestructive, .idempotent, .closedWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.disconnectAFP(sessionID: try reqString(args, "session_id")))
    }
}

/// `afp_volumes`: lists, opens and closes a server's volumes, or reads their size.
struct AFPVolumesTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let val = try await standalone.manageVolumes(
            sessionID: try reqString(args, "session_id"),
            action: try reqString(args, "action"),
            volume: args["volume"]?.stringValue,
            volumePasswordEnv: args["volume_password_env"]?.stringValue
        )
        return MCPValueCodec.result(val)
    }
}

/// `afp_ls`: lists a folder.
struct AFPListTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let target = try resolveFileTargetArg(args)
        return MCPValueCodec.result(try await standalone.listFiles(
            target: target,
            includeHidden: args["include_hidden"]?.boolValue ?? false
        ))
    }
}

/// `afp_stat`: reads all that is known about one file or folder.
struct AFPStatTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let target = try resolveFileTargetArg(args)
        return MCPValueCodec.result(try await standalone.statFile(
            target: target,
            includeRecursiveSize: args["include_recursive_size"]?.boolValue ?? false
        ))
    }
}

/// `afp_read_file`: reads a file's data or resource fork.
struct AFPReadFileTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let target = try resolveFileTargetArg(args)
        return MCPValueCodec.result(try await standalone.readFile(
            target: target,
            fork: args["fork"]?.stringValue ?? "data",
            encoding: args["encoding"]?.stringValue ?? "auto",
            offset: args["offset"]?.intValue,
            length: args["length"]?.intValue
        ))
    }
}

/// `afp_write_file`: writes a file on a server.
struct AFPWriteFileTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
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
}

/// `afp_transfer`: copies files with both forks between this computer, servers, disk images and archives.
struct AFPTransferTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        guard let srcVal = args["source"], let dstVal = args["destination"],
              let src = try decodeOpt(FileTarget.self, srcVal),
              let dst = try decodeOpt(FileTarget.self, dstVal) else {
            throw AfterTalkMCPError.invalidArgument("'source' and 'destination' must be valid FileTarget objects.")
        }
        let reporter: MCPProgressReporter = { progress, total, message in
            try? await context.reportProgress(progress, total: total, message: message)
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
}

/// `afp_manage_entry`: creates a folder, or renames, moves, copies or deletes an item on a server.
struct AFPManageEntryTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.manageEntry(
            sessionID: try reqString(args, "session_id"),
            action: try reqString(args, "action"),
            path: try reqString(args, "path"),
            destination: args["destination"]?.stringValue,
            volume: args["volume"]?.stringValue,
            recursive: args["recursive"]?.boolValue ?? false
        ))
    }
}
#endif
