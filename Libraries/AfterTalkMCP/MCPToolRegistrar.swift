// MCPToolRegistrar.swift
// AfterTalkMCP
//
// Registers all AfterTalkMCP tools across the 6 capability profiles:
// - core:     talk_*, afp_*, mac_*, print_*
// - services: service_list, service_start, service_stop, service_status, service_action
// - p2p:      p2p_status, p2p_configure, p2p_peer
// - mounts:   mount_list, mount_volume, unmount_volume
// - remote:   ppc_list_ports, ppc_get_dictionary, ppc_send_event, ana_discover, ana_command, ana_screenshot, ana_input
// - gui:      gui_get_state, gui_dispatch, gui_screenshot (when attached to AfterTalkGUI)

#if !os(WASI)
import Foundation
import MCP

/// Registers all enabled MCP tools on an official `MCP.Server` instance.
public enum MCPToolRegistrar {
    public static func registerAll(
        on server: Server,
        backend: any AfterTalkMCPBackend,
        approvalStore: MCPApprovalStore?,
        defaultClientName: String,
        resolveClientName: (@Sendable (Server.HandlerContext) async -> String)? = nil
    ) async {
        let profiles = backend.configuration.enabledProfiles

        // Helper wrapping execution with uniform error handling and activity recording.
        @Sendable func add(
            _ tool: Tool,
            mutating: Bool = false,
            handler: @escaping @Sendable ([String: Value], Server.HandlerContext) async throws -> CallTool.Result
        ) async {
            await server.addTool(tool) { args, ctx in
                let resolvedClientName: String
                if let resolveClientName {
                    resolvedClientName = await resolveClientName(ctx)
                } else {
                    let raw = ctx.clientInfo?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let base = raw.isEmpty ? defaultClientName : raw
                    resolvedClientName = await approvalStore?.displayName(for: base) ?? base
                }

                let clientReadOnly: Bool
                if mutating, let store = approvalStore {
                    clientReadOnly = await store.isClientReadOnly(resolvedClientName)
                } else {
                    clientReadOnly = false
                }
                if mutating && (backend.configuration.readOnly || clientReadOnly) {
                    throw AfterTalkMCPError.readOnlyMode(tool.name)
                }
                do {
                    let result = try await handler(args, ctx)
                    await approvalStore?.recordActivity(
                        clientName: resolvedClientName,
                        operation: tool.name,
                        detail: summarizeArgs(args),
                        succeeded: !result.isError
                    )
                    return result
                } catch {
                    await approvalStore?.recordActivity(
                        clientName: resolvedClientName,
                        operation: tool.name,
                        detail: error.localizedDescription,
                        succeeded: false
                    )
                    throw error
                }
            }
        }

        // MARK: - Profile: core (Discovery, Diagnostics & Packet Inspector)

        if profiles.contains(.core) {
            await add(Tool(
                name: "talk_list_interfaces",
                description: "List host Ethernet interfaces (with default route & BPF/XPC status) and USB serial devices (for TashTalk LocalTalk and ARAP dial-in). Host-only; requires no software on any remote Mac. Call first when choosing an interface for AppleTalk operations.",
                inputSchema: objSchema(properties: [:]),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { _, _ in
                let val = await backend.listInterfaces()
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "talk_zones",
                description: "Discover AppleTalk router and zones via RTMP/ZIP (GetNetInfo, GetMyZone, GetZoneList / GetLocalZones). Requires only an AppleTalk router or network segment on the selected transport; no special guest software required.",
                inputSchema: objSchema(properties: [
                    "transport": transportSchema(),
                    "local_only": ["type": "boolean", "description": "Return only zones on the local cable (ZIP GetLocalZones)."],
                    "timeout_seconds": ["type": "number", "description": "Discovery timeout in seconds (default 2.0)."],
                ]),
                annotations: [.readOnly, .openWorld]
            )) { args, _ in
                let tx = decodeOpt(TransportSpec.self, args["transport"])
                let localOnly = args["local_only"]?.boolValue ?? false
                let timeout = args["timeout_seconds"]?.doubleValue ?? 2.0
                let val = try await backend.listZones(transport: tx, localOnly: localOnly, timeoutSeconds: timeout)
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "talk_discover",
                description: "Unified InterPoll NBP + Bonjour (_afpovertcp._tcp) + SLP (UDP 427) + Saved Servers + P2P discovery. Start here to map available Classic Macs and see what is enabled on each one: use nbp_type='=' to discover all entity types including AFPServer (File Sharing), PPCToolBox (Program Linking), 'MLS 2.0' (Apple Network Assistant), LaserWriter (printers), TimeLord, and Workstation. Requires only AppleTalk or TCP/IP networking on the remote Mac.",
                inputSchema: objSchema(properties: [
                    "transport": transportSchema(),
                    "nbp_object": ["type": "string", "description": "NBP object filter (default '=')."],
                    "nbp_type": ["type": "string", "description": "NBP type filter ('AFPServer', 'LaserWriter', 'PPCToolBox', 'MLS 2.0', or '=' for all)."],
                    "zone": ["type": "string", "description": "AppleTalk zone filter (default '*')."],
                    "probe_afp": ["type": "boolean", "description": "Probe discovered TCP AFP servers with DSI GetStatus (default true)."],
                    "group_by_machine": ["type": "boolean", "description": "Group results into per-Mac capability cards (default true)."],
                    "timeout_seconds": ["type": "number", "description": "Discovery timeout in seconds (default 3.0)."],
                ]),
                annotations: [.readOnly, .openWorld]
            )) { args, _ in
                let val = try await backend.discoverNetwork(
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    nbpObject: args["nbp_object"]?.stringValue,
                    nbpType: args["nbp_type"]?.stringValue,
                    zone: args["zone"]?.stringValue,
                    probeAFP: args["probe_afp"]?.boolValue ?? true,
                    groupByMachine: args["group_by_machine"]?.boolValue ?? true,
                    timeoutSeconds: args["timeout_seconds"]?.doubleValue ?? 3.0
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "talk_probe",
                description: "Unified single-call L2/L3/L7 probe & liveness check: resolves NBP -> AppleTalk address & AARP MAC, runs AEP Echo ping (RTT/loss; built into every AppleTalk Mac), runs unauthenticated AFP FPGetSrvrInfo/DSI GetStatus (reveals AFP version, UAMs, and server name when File Sharing/AppleShare is enabled), and checks active session health. Requires no credentials or third-party guest software.",
                inputSchema: objSchema(
                    properties: [
                        "target": ["type": "string", "description": "Saved server name, session_id, hostname/IP, AppleTalk net.node.socket, or NBP name."],
                        "transport": transportSchema(),
                        "checks": ["type": "array", "items": ["type": "string"], "description": "Subset of ['resolve','ping','afp','session'] (default: all applicable)."],
                        "ping_count": ["type": "integer", "description": "AEP echo packet count (default 3, max 20)."],
                        "payload_size": ["type": "integer", "description": "AEP echo payload bytes (default 32)."],
                    ],
                    required: ["target"]
                ),
                annotations: [.readOnly, .idempotent, .openWorld]
            )) { args, _ in
                let target = try reqString(args, "target")
                let checks = args["checks"]?.arrayValue?.compactMap(\.stringValue)
                let val = try await backend.probeTarget(
                    target: target,
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    checks: checks,
                    pingCount: min(20, max(1, args["ping_count"]?.intValue ?? 3)),
                    payloadSize: min(512, max(0, args["payload_size"]?.intValue ?? 32))
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "talk_sniff",
                description: "One-shot bounded live AppleTalk packet capture & protocol dissection (AARP, RTMP, ZIP, NBP, ATP, ASP/AFP, PAP, AEP, ADSP, DDP) with credential redaction. Passive host-side capture; requires no software on remote Macs. For continuous background capture across multiple tool calls, use service_start(kind:'packet_monitor') + talk_packets.",
                inputSchema: objSchema(properties: [
                    "transport": transportSchema(),
                    "protocols": ["type": "array", "items": ["type": "string"], "description": "Protocol filters (aarp, rtmp, zip, nbp, atp, asp, afp, pap, aep, adsp, ddp)."],
                    "max_packets": ["type": "integer", "description": "Maximum packets to capture (default 50, max 500)."],
                    "duration_seconds": ["type": "number", "description": "Capture duration in seconds (default 5, max 30)."],
                    "include_hex": ["type": "boolean", "description": "Include redacted hex/ASCII dumps (default false)."],
                    "redact_credentials": ["type": "boolean", "description": "Mask AFP password/auth bytes (default true)."],
                ]),
                annotations: [.readOnly, .openWorld]
            )) { args, _ in
                let val = try await backend.sniffPackets(
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    protocols: args["protocols"]?.arrayValue?.compactMap(\.stringValue),
                    maxPackets: min(500, max(1, args["max_packets"]?.intValue ?? 50)),
                    durationSeconds: min(30.0, max(0.2, args["duration_seconds"]?.doubleValue ?? 5.0)),
                    includeHex: args["include_hex"]?.boolValue ?? false,
                    redactCredentials: args["redact_credentials"]?.boolValue ?? true
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "talk_packets",
                description: "Query, filter, paginate, or drill into the host's live 2,000-packet Packet Monitor ring buffer (populated by service_start(kind:'packet_monitor') or AfterTalkGUI). Host-only; no remote Mac software required. Pass packet_id (numeric or 'selected' for the packet clicked in AfterTalkGUI) for full decoded field details and redacted hex dump.",
                inputSchema: objSchema(properties: [
                    "packet_id": ["type": "string", "description": "Numeric packet ID or 'selected' to inspect the packet selected in AfterTalkGUI."],
                    "protocols": ["type": "array", "items": ["type": "string"]],
                    "search": ["type": "string", "description": "Substring search matching protocol summary, addresses, or decoded fields."],
                    "source": ["type": "string"],
                    "destination": ["type": "string"],
                    "since_id": ["type": "integer", "description": "Return only packets with id > since_id."],
                    "limit": ["type": "integer", "description": "Max packet summaries to return (default 50, max 500)."],
                    "include_details": ["type": "boolean", "description": "Include structured decoded field list (default true for single packet, false for lists)."],
                    "include_hex": ["type": "boolean", "description": "Include redacted hex/ASCII dump (default true for single packet, false for lists)."],
                    "redact_credentials": ["type": "boolean", "description": "Mask AFP credentials (default true)."],
                ]),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { args, _ in
                let pid: String?
                if let s = args["packet_id"]?.stringValue {
                    pid = s
                } else if let n = args["packet_id"]?.intValue {
                    pid = "\(n)"
                } else {
                    pid = nil
                }
                let isSingle = pid != nil
                let val = try await backend.queryPackets(
                    packetID: pid,
                    protocols: args["protocols"]?.arrayValue?.compactMap(\.stringValue),
                    search: args["search"]?.stringValue,
                    source: args["source"]?.stringValue,
                    destination: args["destination"]?.stringValue,
                    sinceID: args["since_id"]?.intValue.map { UInt64(max(0, $0)) },
                    limit: min(500, max(1, args["limit"]?.intValue ?? 50)),
                    includeDetails: args["include_details"]?.boolValue ?? isSingle,
                    includeHex: args["include_hex"]?.boolValue ?? isSingle,
                    redactCredentials: args["redact_credentials"]?.boolValue ?? true
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "talk_decode_packet",
                description: "Stateless local AppleTalk protocol dissector: decode raw hex or base64 Ethernet/802.3 SNAP frame or DDP datagram bytes via AppleTalkPacketDecoder. Offline/host-only; no remote Mac required.",
                inputSchema: objSchema(
                    properties: [
                        "data": ["type": "string", "description": "Hex string (spaces allowed) or base64-encoded raw bytes."],
                        "layer": ["type": "string", "enum": ["ethernet_frame", "ddp_datagram"], "description": "Input framing layer (default 'ethernet_frame')."],
                        "redact_credentials": ["type": "boolean", "description": "Mask AFP auth bytes (default true)."],
                    ],
                    required: ["data"]
                ),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { args, _ in
                let raw = try reqString(args, "data")
                let layer = args["layer"]?.stringValue ?? "ethernet_frame"
                let val = try backend.decodeRawPacket(
                    data: raw,
                    layer: layer,
                    redactCredentials: args["redact_credentials"]?.boolValue ?? true
                )
                return MCPValueCodec.result(val)
            }

            // MARK: - Profile: core (AFP Client, Classic Mac Inspection & Archives)

            await add(Tool(
                name: "afp_connect",
                description: "Connect and authenticate an AFP file-sharing session (reusing saved/Keychain credentials or an existing AfterTalkGUI session) and optionally open an initial volume. Remote Mac requirement: built-in Personal File Sharing enabled (Control Panels -> Sharing Setup / File Sharing; check 'Enable File Sharing clients to connect over TCP/IP' on Mac OS 9 for TCP port 548) or AppleShare / AppleShare IP Server / Netatalk running. No third-party guest software needed.",
                inputSchema: objSchema(properties: [
                    "saved_server": ["type": "string", "description": "Saved server name or key from SavedServerStore (uses Keychain credentials automatically)."],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "volume": ["type": "string", "description": "Optional volume name to open immediately."],
                    "read_only": ["type": "boolean", "description": "Open session read-only."],
                    "open_in_gui": ["type": "boolean", "description": "When attached to AfterTalkGUI, also open a Platinum Finder window for the volume."],
                ]),
                annotations: [.nonDestructive, .openWorld]
            )) { args, _ in
                let val = try await backend.connectAFP(
                    savedServer: args["saved_server"]?.stringValue,
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                    volume: args["volume"]?.stringValue,
                    readOnly: args["read_only"]?.boolValue,
                    openInGUI: args["open_in_gui"]?.boolValue ?? false
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "afp_disconnect",
                description: "Close open volumes and cleanly disconnect an active AFP session (CloseSess). Always disconnect before asking a Classic Mac to turn off File Sharing or install AppleShare IP.",
                inputSchema: objSchema(
                    properties: ["session_id": ["type": "string"]],
                    required: ["session_id"]
                ),
                annotations: [.nonDestructive, .idempotent, .closedWorld]
            )) { args, _ in
                let sid = try reqString(args, "session_id")
                return MCPValueCodec.result(try await backend.disconnectAFP(sessionID: sid))
            }

            await add(Tool(
                name: "afp_volumes",
                description: "List, open, close, or inspect volume statistics (capacity/free bytes) on an active AFP session opened with afp_connect.",
                inputSchema: objSchema(
                    properties: [
                        "session_id": ["type": "string"],
                        "action": ["type": "string", "enum": ["list", "open", "close", "stats"]],
                        "volume": ["type": "string"],
                        "volume_password_env": ["type": "string"],
                    ],
                    required: ["session_id", "action"]
                ),
                annotations: [.readOnly, .openWorld]
            )) { args, _ in
                let val = try await backend.manageVolumes(
                    sessionID: try reqString(args, "session_id"),
                    action: try reqString(args, "action"),
                    volume: args["volume"]?.stringValue,
                    volumePasswordEnv: args["volume_password_env"]?.stringValue
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "afp_ls",
                description: "List entries in an AFP folder (requires active afp_connect session), local host directory, local HFS/NDIF disk image (.dsk/.img/.smi/.iso — no remote Mac needed), or Classic Mac archive (.sit/.sitx/.bin/.hqx) using unified FileTarget. Accepts both '/' and HFS ':' path separators.",
                inputSchema: objSchema(
                    properties: [
                        "target": fileTargetSchema(),
                        "session_id": ["type": "string", "description": "Shorthand for FileTarget(kind:'afp')."],
                        "volume": ["type": "string"],
                        "path": ["type": "string"],
                        "include_hidden": ["type": "boolean"],
                    ]
                ),
                annotations: [.readOnly, .openWorld]
            )) { args, _ in
                let target = try resolveFileTargetArg(args)
                let val = try await backend.listFiles(
                    target: target,
                    includeHidden: args["include_hidden"]?.boolValue ?? false
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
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
                let val = try await backend.statFile(
                    target: target,
                    includeRecursiveSize: args["include_recursive_size"]?.boolValue ?? false
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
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
                let val = try await backend.readFile(
                    target: target,
                    fork: args["fork"]?.stringValue ?? "data",
                    encoding: args["encoding"]?.stringValue ?? "auto",
                    offset: args["offset"]?.intValue,
                    length: args["length"]?.intValue
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "afp_write_file",
                description: "Create or overwrite a remote AFP file's data fork (auto-converting UTF-8/LF -> MacRoman/CR for TEXT), optional Type/Creator, and optional create_parents auto-mkdir. Requires an active writable AFP session (afp_connect). For dual-fork apps, Disk Copy images, or extracting from archives/ISOs, use afp_transfer instead.",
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
                let val = try await backend.writeFile(
                    sessionID: try reqString(args, "session_id"),
                    volume: args["volume"]?.stringValue,
                    path: try reqString(args, "path"),
                    content: try reqString(args, "content"),
                    encoding: args["encoding"]?.stringValue ?? "macroman",
                    fileType: args["file_type"]?.stringValue,
                    creator: args["creator"]?.stringValue,
                    overwrite: args["overwrite"]?.boolValue ?? false,
                    createParents: args["create_parents"]?.boolValue ?? false
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "afp_transfer",
                description: "Dual-fork + FinderInfo copy/upload/download/extract between any two FileTargets (local <-> AFP, or extract directly from .sit/.hqx/.bin/.dsk/.img/.iso straight onto a Classic Mac AFP volume without host unpacking!). Streams live MCP notifications/progress (when _meta.progressToken is supplied) and updates the subscribable aftertalk://transfers resource with live byte counts and throughput. Remote AFP destinations require an active writable afp_connect session (built-in File Sharing or AppleShare on the Classic Mac). Pair with ppc_send_event or ana_input to launch uploaded installers/apps.",
                inputSchema: objSchema(
                    properties: [
                        "source": fileTargetSchema(),
                        "destination": fileTargetSchema(),
                        "preserve_metadata": ["type": "boolean"],
                        "create_parents": ["type": "boolean"],
                        "clear_has_been_inited": ["type": "boolean", "description": "Clear kHasBeenInited on uploaded APPL files so Classic Finder auto-registers BNDL/icons (default true)."],
                    ],
                    required: ["source", "destination"]
                ),
                annotations: [.destructive, .openWorld]
            ), mutating: true) { args, ctx in
                guard let srcVal = args["source"], let dstVal = args["destination"],
                      let src = decodeOpt(FileTarget.self, srcVal),
                      let dst = decodeOpt(FileTarget.self, dstVal) else {
                    throw AfterTalkMCPError.invalidArgument("'source' and 'destination' must be valid FileTarget objects.")
                }
                let reporter: MCPProgressReporter = { progress, total, message in
                    try? await ctx.reportProgress(progress, total: total, message: message)
                }
                let val = try await backend.transferFile(
                    source: src,
                    destination: dst,
                    preserveMetadata: args["preserve_metadata"]?.boolValue ?? true,
                    createParents: args["create_parents"]?.boolValue ?? true,
                    clearHasBeenInited: args["clear_has_been_inited"]?.boolValue ?? true,
                    progress: reporter
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "afp_manage_entry",
                description: "Create folder (mkdir), rename, move, copy, or delete (optionally recursive) on an active writable AFP session (afp_connect).",
                inputSchema: objSchema(
                    properties: [
                        "session_id": ["type": "string"],
                        "action": ["type": "string", "enum": ["mkdir", "rename", "move", "copy", "delete"]],
                        "path": ["type": "string"],
                        "destination": ["type": "string"],
                        "volume": ["type": "string"],
                        "recursive": ["type": "boolean"],
                    ],
                    required: ["session_id", "action", "path"]
                ),
                annotations: [.destructive, .openWorld]
            ), mutating: true) { args, _ in
                let val = try await backend.manageEntry(
                    sessionID: try reqString(args, "session_id"),
                    action: try reqString(args, "action"),
                    path: try reqString(args, "path"),
                    destination: args["destination"]?.stringValue,
                    volume: args["volume"]?.stringValue,
                    recursive: args["recursive"]?.boolValue ?? false
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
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
            )) { args, _ in
                let action = try reqString(args, "action")
                if action == "set_type_creator" && backend.configuration.readOnly {
                    throw AfterTalkMCPError.readOnlyMode("mac_metadata(set_type_creator)")
                }
                let target = try resolveFileTargetArg(args, allowRootDefault: action == "query_dtdb")
                let val = try await backend.macMetadata(
                    action: action,
                    target: target,
                    fileType: args["file_type"]?.stringValue,
                    creator: args["creator"]?.stringValue
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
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
                let val = try await backend.listResources(
                    target: target,
                    resourceType: args["resource_type"]?.stringValue
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "mac_read_resource",
                description: "Read and decode a specific Classic Mac resource (type + ID) from any FileTarget (AFP, local, disk_image, or archive): decodes TEXT/STR/STR#/vers/SIZE/styl, renders PICT to PNG ImageContent, and decodes Macintosh snd resources to WAV AudioContent.",
                inputSchema: objSchema(
                    properties: [
                        "target": fileTargetSchema(),
                        "session_id": ["type": "string"],
                        "volume": ["type": "string"],
                        "path": ["type": "string"],
                        "resource_type": ["type": "string", "description": "4-character resource type (e.g. 'vers', 'STR ', 'PICT', 'snd ', 'TEXT')."],
                        "resource_id": ["type": "integer"],
                        "format": ["type": "string", "enum": ["auto", "text", "hex", "base64", "media"]],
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
                let (payload, media) = try await backend.readResource(
                    target: target,
                    resourceType: rType,
                    resourceID: Int16(idInt),
                    format: args["format"]?.stringValue ?? "auto"
                )
                return MCPValueCodec.result(payload, extraContent: media)
            }

            await add(Tool(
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
                let (payload, pngData) = try await backend.getIcon(
                    target: target,
                    sessionID: args["session_id"]?.stringValue,
                    creator: args["creator"]?.stringValue,
                    fileType: args["file_type"]?.stringValue,
                    size: args["size"]?.intValue ?? 32
                )
                return MCPValueCodec.result(
                    payload,
                    extraContent: [.image(pngData, mimeType: "image/png")]
                )
            }

            await add(Tool(
                name: "mac_encode_archive",
                description: "Export any Classic Mac FileTarget (preserving data fork, resource fork, and FinderInfo) to a local MacBinary (.bin) or BinHex 4.0 (.hqx) archive on the host. No remote Mac required for local/disk_image/archive sources.",
                inputSchema: objSchema(
                    properties: [
                        "source": fileTargetSchema(),
                        "output_local_path": ["type": "string"],
                        "format": ["type": "string", "enum": ["macbinary", "binhex"]],
                    ],
                    required: ["source", "output_local_path", "format"]
                ),
                annotations: [.destructive, .closedWorld]
            ), mutating: true) { args, _ in
                guard let src = decodeOpt(FileTarget.self, args["source"]) else {
                    throw AfterTalkMCPError.invalidArgument("'source' must be a valid FileTarget.")
                }
                let val = try await backend.encodeArchive(
                    source: src,
                    outputLocalPath: try reqString(args, "output_local_path"),
                    format: try reqString(args, "format")
                )
                return MCPValueCodec.result(val)
            }

            // MARK: - Profile: core (Printing Client)

            await add(Tool(
                name: "print_printers",
                description: "Discover AppleTalk printers (LaserWriter, ImageWriter, LQ, DeskWriter, StyleWriter) via NBP and query live PAP status, or query one specific printer. Requires a network-attached AppleTalk printer or a Classic Mac with Printer Share / GrayShare enabled (or AfterTalk's own print_server).",
                inputSchema: objSchema(properties: [
                    "printer": ["type": "string", "description": "Optional specific printer NBP name or net.node.socket."],
                    "transport": transportSchema(),
                    "zone": ["type": "string"],
                    "printer_types": ["type": "array", "items": ["type": "string"]],
                    "query_status": ["type": "boolean"],
                ]),
                annotations: [.readOnly, .openWorld]
            )) { args, _ in
                let val = try await backend.queryPrinters(
                    printer: args["printer"]?.stringValue,
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    zone: args["zone"]?.stringValue,
                    printerTypes: args["printer_types"]?.arrayValue?.compactMap(\.stringValue),
                    queryStatus: args["query_status"]?.boolValue ?? true
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "print_send",
                description: "Send a local file (.ps, .pdf, .txt), inline text, or PostScript payload to a LaserWriter or vintage AppleTalk printer over PAP. Requires a reachable PAP printer (discoverable with print_printers).",
                inputSchema: objSchema(
                    properties: [
                        "printer": ["type": "string"],
                        "local_path": ["type": "string"],
                        "text_content": ["type": "string"],
                        "postscript_content": ["type": "string"],
                        "printer_type": ["type": "string", "enum": ["laserwriter", "imagewriter", "lq", "deskwriter", "stylewriter"]],
                        "transport": transportSchema(),
                        "zone": ["type": "string"],
                    ],
                    required: ["printer"]
                ),
                annotations: [.nonDestructive, .openWorld]
            ), mutating: true) { args, _ in
                let val = try await backend.sendPrintJob(
                    printer: try reqString(args, "printer"),
                    localPath: args["local_path"]?.stringValue,
                    textContent: args["text_content"]?.stringValue,
                    postscriptContent: args["postscript_content"]?.stringValue,
                    printerType: args["printer_type"]?.stringValue,
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    zone: args["zone"]?.stringValue
                )
                return MCPValueCodec.result(val)
            }
        }

        // MARK: - Profile: services (Unified Lifecycle for All 10 Daemons)

        if profiles.contains(.services) {
            await add(Tool(
                name: "service_list",
                description: "List all configured and running host-side AfterTalk daemons (packet_monitor, afp_server, print_server, router, macip, time_server, netboot, retro_proxy, arap, adsp_bridge). Host-only; no remote Mac software required.",
                inputSchema: objSchema(properties: [
                    "kind": ["type": "string"],
                ]),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { args, _ in
                return MCPValueCodec.result(await backend.listServices(kind: args["kind"]?.stringValue))
            }

            await add(Tool(
                name: "service_start",
                description: "Start a host-side AfterTalk daemon that Classic Macs connect TO using built-in OS features (no third-party guest software required): afp_server (mount from Chooser -> AppleShare — great for sharing installers when File Sharing isn't enabled on the Mac), print_server/lpr (Chooser -> LaserWriter/Desktop Printer), router (Phase 2 AppleTalk routing/zones), macip (IP-over-AppleTalk NAT via MacTCP/Open Transport), time_server (TimeLord/SNTP), netboot (New World PPC diskless boot), retro_proxy (TLS/HTTP 1.1 bridge for Classic browsers), arap (Remote Access dial-in), adsp_bridge, or packet_monitor. When GUI-attached, delegates to AfterTalkGUI's live service controllers.",
                inputSchema: objSchema(
                    properties: [
                        "kind": ["type": "string", "enum": ["packet_monitor", "afp_server", "print_server", "print", "lpr", "router", "macip", "time_server", "netboot", "retro_proxy", "arap", "adsp_bridge"]],
                        "config": ["type": "object", "description": "Kind-specific configuration object (e.g. for afp_server: {server_name?, volumes, enable_appletalk?, enable_tcp?, tcp_port?, allow_guest?, auth_user?, auth_pass?, allow_change_password?})."],
                        "service_id": ["type": "string"],
                    ],
                    required: ["kind"]
                ),
                annotations: [.nonDestructive, .openWorld]
            ), mutating: true) { args, _ in
                let val = try await backend.startService(
                    kind: try reqString(args, "kind"),
                    config: args["config"]?.objectValue,
                    serviceID: args["service_id"]?.stringValue
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "service_stop",
                description: "Gracefully stop a running host-side AfterTalk daemon (supports optional AFP shutdown countdown grace_seconds that notifies connected Classic Macs via Attention banners).",
                inputSchema: objSchema(
                    properties: [
                        "service_id": ["type": "string"],
                        "grace_seconds": ["type": "integer"],
                    ],
                    required: ["service_id"]
                ),
                annotations: [.destructive, .idempotent, .closedWorld]
            ), mutating: true) { args, _ in
                let val = try await backend.stopService(
                    serviceID: try reqString(args, "service_id"),
                    graceSeconds: args["grace_seconds"]?.intValue
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "service_status",
                description: "Fetch the live typed runtime status snapshot for a host-side AfterTalk service (RouterSnapshot, MacIPGatewaySnapshot, connected AFP sessions, received print jobs, NetBoot clients, proxy stats, ARAP sessions, time stats).",
                inputSchema: objSchema(
                    properties: ["service_id": ["type": "string"]],
                    required: ["service_id"]
                ),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { args, _ in
                return MCPValueCodec.result(try await backend.serviceStatus(serviceID: try reqString(args, "service_id")))
            }

            await add(Tool(
                name: "service_action",
                description: "Execute a live control action on a host-side AfterTalk service (afp_server: broadcast_message/disconnect_session; packet_monitor: clear/set_filters/select_packet; print_server: list_jobs; arap: disconnect_client).",
                inputSchema: objSchema(
                    properties: [
                        "service_id": ["type": "string"],
                        "action": ["type": "string"],
                        "params": ["type": "object"],
                    ],
                    required: ["service_id", "action"]
                ),
                annotations: [.destructive, .openWorld]
            ), mutating: true) { args, _ in
                let val = try await backend.serviceAction(
                    serviceID: try reqString(args, "service_id"),
                    action: try reqString(args, "action"),
                    params: args["params"]?.objectValue
                )
                return MCPValueCodec.result(val)
            }
        }

        // MARK: - Profile: p2p (Serverless P2P Trusted Peers)

        if profiles.contains(.p2p) {
            await add(Tool(
                name: "p2p_status",
                description: "Inspect host P2P Trusted Peers Ed25519 identity (peer code & fingerprint — never private keys), Nostr relay status, Trusted Peers, pending requests, and optional live online Directory search. Connects two AfterTalk hosts over the Internet; Classic Macs on either LAN need no extra software.",
                inputSchema: objSchema(properties: [
                    "include_directory": ["type": "boolean"],
                    "query": ["type": "string"],
                    "access_filter": ["type": "string", "enum": ["all", "public", "approval"]],
                ]),
                annotations: [.readOnly, .openWorld]
            )) { args, _ in
                let val = try await backend.p2pStatus(
                    includeDirectory: args["include_directory"]?.boolValue ?? false,
                    query: args["query"]?.stringValue,
                    accessFilter: args["access_filter"]?.stringValue
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "p2p_configure",
                description: "Enable/disable host P2P Trusted Peers and update visibility ('unlisted'|'discoverable'|'public'), display name, AppleTalk zone, or Nostr relay settings.",
                inputSchema: objSchema(properties: [
                    "enabled": ["type": "boolean"],
                    "visibility": ["type": "string", "enum": ["unlisted", "discoverable", "public"]],
                    "display_name": ["type": "string"],
                    "zone": ["type": "string"],
                    "note": ["type": "string"],
                    "relays": ["type": "array", "items": ["type": "string"]],
                    "relay_only": ["type": "boolean"],
                ]),
                annotations: [.nonDestructive, .openWorld]
            ), mutating: true) { args, _ in
                return MCPValueCodec.result(try await backend.p2pConfigure(params: args))
            }

            await add(Tool(
                name: "p2p_peer",
                description: "Manage host P2P Trusted Peers & ACLs: create invite links, request trust, connect to Public nodes, approve/ignore/cancel/revoke/block peers (by aft1... ID or short fingerprint prefix), and update permissions or per-share ACLs. Requires another AfterTalk peer (or compatible WebRTC/Nostr bridge).",
                inputSchema: objSchema(
                    properties: [
                        "action": ["type": "string", "enum": ["invite", "request", "connect_public", "approve", "ignore", "cancel", "revoke", "block", "set_permissions", "set_share_acl"]],
                        "peer_id": ["type": "string", "description": "Full aft1... peer code, aftertalk://peer/... URI, or short fingerprint prefix (e.g. A7F2-91C4)."],
                        "greeting": ["type": "string"],
                        "expires_hours": ["type": "number"],
                        "permissions": ["type": "object", "description": "{apple_share, printing, bridge_local_macs, hub_mode}."],
                        "share_overrides": ["type": "object", "description": "Map of shareName -> 'default'|'hidden'|'read_only'|'read_write'."],
                    ],
                    required: ["action"]
                ),
                annotations: [.destructive, .openWorld]
            ), mutating: true) { args, _ in
                var shareMap: [String: String]? = nil
                if let obj = args["share_overrides"]?.objectValue {
                    shareMap = obj.compactMapValues(\.stringValue)
                }
                let val = try await backend.p2pPeerAction(
                    action: try reqString(args, "action"),
                    peerID: args["peer_id"]?.stringValue,
                    greeting: args["greeting"]?.stringValue,
                    expiresHours: args["expires_hours"]?.doubleValue,
                    permissions: args["permissions"]?.objectValue,
                    shareOverrides: shareMap
                )
                return MCPValueCodec.result(val)
            }
        }

        // MARK: - Profile: mounts (OS Volume Mounts — FSKit / Linux FUSE 3)

        if profiles.contains(.mounts) {
            await add(Tool(
                name: "mount_list",
                description: "List active local OS volume mounts of remote AFP servers and host mount subsystem health (macOS FSKit/Helper or Linux /dev/fuse + fusermount3).",
                inputSchema: objSchema(properties: [:]),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { _, _ in
                return MCPValueCodec.result(await backend.listMounts())
            }

            await add(Tool(
                name: "mount_volume",
                description: "Mount a remote Classic Mac AFP volume into the local host filesystem via Linux FUSE 3 (AFPFuse) or macOS FSKit. Remote Mac requirement: built-in File Sharing or AppleShare running on the Classic Mac (same as afp_connect).",
                inputSchema: objSchema(
                    properties: [
                        "mount_point": ["type": "string"],
                        "saved_server": ["type": "string"],
                        "transport": transportSchema(),
                        "credentials": credentialSchema(),
                        "volume": ["type": "string"],
                        "read_only": ["type": "boolean"],
                    ],
                    required: ["mount_point"]
                ),
                annotations: [.nonDestructive, .openWorld]
            ), mutating: true) { args, _ in
                let val = try await backend.mountVolume(
                    mountPoint: try reqString(args, "mount_point"),
                    savedServer: args["saved_server"]?.stringValue,
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                    volume: args["volume"]?.stringValue,
                    readOnly: args["read_only"]?.boolValue ?? false
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "unmount_volume",
                description: "Unmount an active local host FUSE or FSKit mount of an AFP volume.",
                inputSchema: objSchema(
                    properties: ["mount_point": ["type": "string"]],
                    required: ["mount_point"]
                ),
                annotations: [.destructive, .idempotent, .closedWorld]
            ), mutating: true) { args, _ in
                return MCPValueCodec.result(try await backend.unmountVolume(mountPoint: try reqString(args, "mount_point")))
            }
        }

        // MARK: - Profile: remote (Program Linking / PPC Toolbox + Apple Network Assistant / ARD)

        if profiles.contains(.remote) {
            await add(Tool(
                name: "ppc_list_ports",
                description: "List running linkable applications on a Classic Mac via Program Linking / PPC Toolbox (AppleTalk ADSP or Mac OS 9 eppc:// TCP 3031) using IPCListPorts. Remote Mac requirement: built-in **Program Linking** enabled in Control Panels -> Sharing Setup / File Sharing (no third-party software needed; on Mac OS 9 also check 'Enable Program Linking clients to connect over TCP/IP' for eppc://) and the user enabled for Program Linking in Users & Groups. Key automation unlock: once the user turns on File Sharing + Program Linking, you can inspect running apps here, discover their commands with ppc_get_dictionary, and drive Finder, Apple System Profiler, and scriptable apps onward via ppc_send_event.",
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
                let val = try await backend.ppcListPorts(
                    target: try reqString(args, "target"),
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    credentials: decodeOpt(CredentialRef.self, args["credentials"])
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "ppc_get_dictionary",
                description: "Fetch and parse a Classic Mac application's live Apple Event terminology dictionary via GetAETE ('ascr'/'gdte'), revealing its exact supported suites, commands, 4CC event codes, parameters, and object classes. Remote Mac requirement: built-in Program Linking enabled (same as ppc_list_ports). Call on 'Finder', 'Apple System Profiler', or any running app returned by ppc_list_ports before sending custom events with ppc_send_event.",
                inputSchema: objSchema(
                    properties: [
                        "target": ["type": "string"],
                        "port_name": ["type": "string", "description": "Linkable application port name from ppc_list_ports (e.g. 'Finder', 'SimpleText', 'Apple System Profiler')."],
                        "transport": transportSchema(),
                        "credentials": credentialSchema(),
                    ],
                    required: ["target", "port_name"]
                ),
                annotations: [.readOnly, .openWorld]
            )) { args, _ in
                let val = try await backend.ppcGetDictionary(
                    target: try reqString(args, "target"),
                    portName: try reqString(args, "port_name"),
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    credentials: decodeOpt(CredentialRef.self, args["credentials"])
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "ppc_send_event",
                description: "Send a Remote Apple Event over built-in Program Linking (oapp, odoc, quit, shut, rest, slep, empt, core/getd, or any 4CC event_class/event_id from ppc_get_dictionary) and return the decoded AEDesc reply. Remote Mac requirement: built-in Program Linking enabled (System 7.0-Mac OS 9.2.2; no third-party software needed). Once Program Linking + File Sharing are enabled by the user, you can autonomously deploy files/apps (afp_transfer), open documents/apps, query Finder/Apple System Profiler properties, empty Trash, restart/shut down, or launch installers. For driving non-scriptable modal GUI dialogs/installers visually, install Apple Network Assistant Client and use ana_screenshot + ana_input.",
                inputSchema: objSchema(
                    properties: [
                        "target": ["type": "string"],
                        "port_name": ["type": "string"],
                        "event_class": ["type": "string", "description": "4-character Apple Event class (e.g. 'aevt', 'fndr', 'core')."],
                        "event_id": ["type": "string", "description": "4-character Apple Event ID (e.g. 'oapp', 'quit', 'rest', 'shut', 'empt')."],
                        "parameters": ["type": "object", "description": "Optional map of 4CC parameter keywords (e.g. '----') to string/int/bool/array values."],
                        "wait_reply": ["type": "boolean"],
                        "transport": transportSchema(),
                        "credentials": credentialSchema(),
                    ],
                    required: ["target", "port_name", "event_class", "event_id"]
                ),
                annotations: [.destructive, .openWorld]
            ), mutating: true) { args, _ in
                let val = try await backend.ppcSendEvent(
                    target: try reqString(args, "target"),
                    portName: try reqString(args, "port_name"),
                    eventClass: try reqString(args, "event_class"),
                    eventID: try reqString(args, "event_id"),
                    parameters: args["parameters"]?.objectValue,
                    waitReply: args["wait_reply"]?.boolValue ?? true,
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    credentials: decodeOpt(CredentialRef.self, args["credentials"])
                )
                return MCPValueCodec.result(val)
            }

            // MARK: Apple Network Assistant (ANA 3.6-4.0) & ARD 1.0-1.2 Remote Administration & Screen Control

            await add(Tool(
                name: "ana_discover",
                description: "Discover remote Macs running Apple Network Assistant (ANA 3.6-4.0) or Apple Remote Desktop (ARD 1.0-1.2) via AppleTalk NBP 'MLS 2.0' (DDP socket 0x27) or IPv4 UDP port 3283 (unauthenticated 0x15->0x06 beacon). Remote Mac requirement: **Apple Network Assistant 3.6-4.0 Client** (Classic Mac OS 7.5-9.2.2) or **Apple Remote Desktop 1.0-1.2 Client** (Mac OS 8.6-9.2.2 / Mac OS X) installed and enabled on the target Mac (not pre-installed in stock Mac OS). If no ANA agent is installed yet, use built-in File Sharing (afp_*) + Program Linking (ppc_*) instead.",
                inputSchema: objSchema(properties: [
                    "transport": transportSchema(),
                    "host": ["type": "string", "description": "Optional IPv4 broadcast/unicast host for UDP discovery (default '255.255.255.255' when transport.type is 'udp')."],
                    "port": ["type": "integer", "description": "UDP port (default 3283)."],
                    "zone": ["type": "string", "description": "AppleTalk zone for NBP 'MLS 2.0' lookup (default '*')."],
                    "timeout_seconds": ["type": "number", "description": "Discovery window in seconds (default 3.0)."],
                ]),
                annotations: [.readOnly, .openWorld]
            )) { args, _ in
                let val = try await backend.anaDiscover(
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    host: args["host"]?.stringValue,
                    port: args["port"]?.intValue.flatMap { UInt16(exactly: $0) },
                    zone: args["zone"]?.stringValue,
                    timeoutSeconds: args["timeout_seconds"]?.doubleValue ?? 3.0
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "ana_command",
                description: "Run a remote workstation admin/inspection command via Apple Network Assistant / ARD 1.x: status (unauthenticated 226 B beacon), privileges, inventory (OS version, CPU, RAM, screen geometry, running apps, volumes), ping, message, lock/unlock (Screen Curtain), launch (open app/file), empty_trash, logout, restart, shutdown, sleep, wake, rename, wol (UDP 3283 Wake-on-LAN), or disconnect (close a cached ana_session_id). Remote Mac requirement: **ANA 3.6-4.0 Client** or **ARD 1.0-1.2 Client** installed and enabled on the remote Mac (Classic default password is often 'xyzzy'; ARD 1.2 on OS X uses username + password).",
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
                annotations: [.destructive, .openWorld]
            ), mutating: true) { args, _ in
                let val = try await backend.anaCommand(
                    target: args["target"]?.stringValue,
                    action: try reqString(args, "action"),
                    anaSessionID: args["ana_session_id"]?.stringValue,
                    params: args["params"]?.objectValue,
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                    timeoutSeconds: args["timeout_seconds"]?.doubleValue ?? 3.0
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "ana_screenshot",
                description: "Capture a live remote Mac display screenshot over Apple Network Assistant / ARD 1.x screen sharing (opcode 0x23/0x03/0x05) and return geometry metadata plus an inline PNG image block. Remote Mac requirement: **ANA 3.6-4.0 Client** or **ARD 1.0-1.2 Client** installed and enabled with Observe/Control privileges on the remote Mac (unlike gui_screenshot, which captures the host AfterTalkGUI app). Automatically selects Classic legacy scanline rects/CLUT for ANA 3.x/4.0 vs 32x32 RGB555 tiles for ARD 1.0+. Set control_mode=true to receive a persistent ana_session_id ready for follow-up ana_input clicks/keystrokes.",
                inputSchema: objSchema(properties: [
                    "target": ["type": "string", "description": "IPv4 host[:port], AppleTalk address, or NBP 'MLS 2.0' name (omit when reusing ana_session_id)."],
                    "ana_session_id": ["type": "string", "description": "Optional persistent ANA session ID to capture from without re-handshaking."],
                    "control_mode": ["type": "boolean", "description": "Negotiate interactive control mode (keeps session alive for follow-up ana_input calls; default false = observe only)."],
                    "keep_session": ["type": "boolean", "description": "Keep the ANA screen-sharing session open and return ana_session_id for fast incremental captures/input (default false unless control_mode=true)."],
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
                    timeoutSeconds: args["timeout_seconds"]?.doubleValue ?? 4.0,
                    maxWidth: args["max_width"]?.intValue,
                    maxHeight: args["max_height"]?.intValue,
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    credentials: decodeOpt(CredentialRef.self, args["credentials"])
                )
                return MCPValueCodec.result(payload, extraContent: [.image(png, mimeType: "image/png")])
            }

            await add(Tool(
                name: "ana_input",
                description: "Send authentic Apple Network Assistant / ARD 1.x remote mouse and keyboard events (opcode 0x20) to drive any Classic Mac or OS X GUI visually (installers, Control Panels, modal dialogs, Finder). Remote Mac requirement: **ANA 3.6-4.0 Client** or **ARD 1.0-1.2 Client** installed and enabled with Control privileges on the remote Mac. Automatically enters control mode, reuses persistent ana_session_id across turns, and when capture_screenshot=true returns an updated inline PNG screenshot after settle_ms.",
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
                        "key": ["type": "string", "description": "Key name ('return', 'tab', 'escape', 'delete', 'up', 'down', 'left', 'right', 'f1'-'f12') or single ASCII character for action='key'."],
                        "text": ["type": "string", "description": "ASCII text string to type character-by-character for action='type'."],
                        "modifiers": ["type": "array", "items": ["type": "string"], "description": "Optional Classic Mac modifiers: 'command', 'shift', 'option', 'control', 'capslock'."],
                        "capture_screenshot": ["type": "boolean", "description": "If true, wait settle_ms and return an updated inline PNG screenshot of the remote Classic Mac."],
                        "settle_ms": ["type": "integer", "description": "Delay in milliseconds before capturing post-input screenshot (default 250)."],
                        "keep_session": ["type": "boolean", "description": "Keep the ANA control session open and return ana_session_id for follow-up input/screenshots (default true)."],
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
                    transport: decodeOpt(TransportSpec.self, args["transport"]),
                    credentials: decodeOpt(CredentialRef.self, args["credentials"]),
                    timeoutSeconds: args["timeout_seconds"]?.doubleValue ?? 4.0
                )
                let extra: [Tool.Content] = png.map { [.image($0, mimeType: "image/png")] } ?? []
                return MCPValueCodec.result(payload, extraContent: extra)
            }
        }

        // MARK: - Profile: gui (Generic Platinum GUI State & Control Bridge)

        if profiles.contains(.gui) {
            await add(Tool(
                name: "gui_get_state",
                description: "Read any slice (or the full MCPInspectable tree) of the LOCAL host AfterTalkGUI app's AppState: focused window, open Finder/DiskImage windows & selected items, Chooser, active alerts/notices, helper diagnostics, settings, and live services. Requires AfterTalkGUI running with MCP Bridge enabled in Settings -> MCP; inspects the host GUI, not a remote Mac.",
                inputSchema: objSchema(properties: [
                    "path": ["type": "string", "description": "Optional JSON-pointer/dotted path (e.g. 'focused', 'windows', 'windows/0/selection', 'chooser', 'settings', 'diagnostics', 'packet_monitor')."],
                ]),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { args, _ in
                return MCPValueCodec.result(try await backend.guiGetState(path: args["path"]?.stringValue))
            }

            await add(Tool(
                name: "gui_dispatch",
                description: "Dispatch a generic GUIAction onto the LOCAL host AfterTalkGUI app (open_window, focus_window, close_window, navigate, select, refresh, patch_settings, set_view, dismiss_alert). Requires AfterTalkGUI running with MCP Bridge enabled; controls the host GUI, not a remote Classic Mac (use ppc_send_event or ana_input for a remote Mac).",
                inputSchema: objSchema(
                    properties: [
                        "action": ["type": "string", "enum": ["open_window", "focus_window", "close_window", "navigate", "select", "refresh", "patch_settings", "set_view", "dismiss_alert"]],
                        "params": ["type": "object"],
                    ],
                    required: ["action"]
                ),
                annotations: [.nonDestructive, .closedWorld]
            ), mutating: true) { args, _ in
                let val = try await backend.guiDispatch(
                    action: try reqString(args, "action"),
                    params: args["params"]?.objectValue
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "gui_screenshot",
                description: "Capture a live Platinum window framebuffer from the LOCAL host AfterTalkGUI app as a PNG ImageContent block. Requires AfterTalkGUI running with MCP Bridge enabled. For capturing a REMOTE Classic Mac's display, use ana_screenshot instead.",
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

    // MARK: - Schema & Argument Helpers

    private static func objSchema(properties: [String: Value], required: [String] = []) -> Value {
        var dict: [String: Value] = [
            "type": "object",
            "properties": .object(properties),
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return .object(dict)
    }

    private static func transportSchema() -> Value {
        .object([
            "type": "object",
            "description": "Optional TransportSpec: {type: 'tcp'|'udp'|'ethertalk'|'ltoudp'|'aurp'|'tashtalk'|'p2p'|'bonjour'|'slp', host?, port?, interface?, ltoudp_group?, aurp_peer?, serial_device?, peer_id?, local_node?}.",
        ])
    }

    private static func credentialSchema() -> Value {
        .object([
            "type": "object",
            "description": "Optional CredentialRef: {mode: 'guest'|'saved'|'env'|'keychain'|'password', username?, password_env?, password?, volume_password_env?}. Prefer password_env or AFTERTALK_PASSWORD over inline password.",
        ])
    }

    private static func fileTargetSchema() -> Value {
        .object([
            "type": "object",
            "description": "Unified FileTarget: {kind:'afp', session_id, volume?, path} | {kind:'local', path} | {kind:'disk_image', source, path} | {kind:'archive', source, path?}.",
        ])
    }

    private static func reqString(_ args: [String: Value], _ key: String) throws -> String {
        guard let str = args[key]?.stringValue, !str.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("Missing required string parameter '\(key)'.")
        }
        return str
    }

    private static func decodeOpt<T: Decodable>(_ type: T.Type, _ value: Value?) -> T? {
        guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func resolveFileTargetArg(_ args: [String: Value], allowRootDefault: Bool = false) throws -> FileTarget {
        if let tVal = args["target"], let target = decodeOpt(FileTarget.self, tVal) {
            return target
        }
        if let sid = args["session_id"]?.stringValue, !sid.isEmpty {
            let path = args["path"]?.stringValue ?? "/"
            return .afp(sessionID: sid, volume: args["volume"]?.stringValue, path: path)
        }
        if let path = args["path"]?.stringValue, !path.isEmpty {
            return .local(path: path)
        }
        if allowRootDefault {
            throw AfterTalkMCPError.invalidArgument("Provide 'target' or 'session_id'.")
        }
        throw AfterTalkMCPError.invalidArgument("Provide 'target' (FileTarget), 'session_id' (+ optional 'path'), or local 'path'.")
    }

    private static func summarizeArgs(_ args: [String: Value]) -> String {
        guard !args.isEmpty else { return "" }
        let safeKeys = args.keys.sorted().filter { !$0.lowercased().contains("password") }
        let parts = safeKeys.prefix(4).compactMap { key -> String? in
            guard let v = args[key] else { return nil }
            if let s = v.stringValue { return "\(key)=\(s)" }
            if let i = v.intValue { return "\(key)=\(i)" }
            if let b = v.boolValue { return "\(key)=\(b)" }
            return nil
        }
        return parts.joined(separator: ", ")
    }
}
#endif
