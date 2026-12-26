// MCPToolRegistrar.swift
// AfterTalkMCP
//
// Registers all AfterTalkMCP tools across the 6 capability profiles:
// - core:     talk_*, afp_*, mac_*, print_*
// - services: service_list, service_start, service_stop, service_status, service_action
// - p2p:      p2p_status, p2p_configure, p2p_peer
// - mounts:   mount_list, mount_volume, unmount_volume
// - remote:   ppc_list_ports, ppc_get_dictionary, ppc_send_event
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
                description: "List host Ethernet interfaces (with default route & BPF/XPC status) and USB serial devices (for TashTalk LocalTalk and ARAP dial-in).",
                inputSchema: objSchema(properties: [:]),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { _, _ in
                let val = await backend.listInterfaces()
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "talk_zones",
                description: "Discover AppleTalk router and zones via RTMP/ZIP (GetNetInfo, GetMyZone, GetZoneList / GetLocalZones).",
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
                description: "Unified InterPoll NBP + Bonjour (_afpovertcp._tcp) + SLP (UDP 427) + Saved Servers + P2P discovery. Use nbp_type='=' to discover all Classic Mac entity types (AFPServer, LaserWriter, PPCToolBox, TimeLord, Workstation, etc.).",
                inputSchema: objSchema(properties: [
                    "transport": transportSchema(),
                    "nbp_object": ["type": "string", "description": "NBP object filter (default '=')."],
                    "nbp_type": ["type": "string", "description": "NBP type filter ('AFPServer', 'LaserWriter', 'PPCToolBox', or '=' for all)."],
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
                description: "Unified single-call L2/L3/L7 probe & liveness check: resolves NBP -> AppleTalk address & AARP MAC, runs AEP Echo ping (RTT/loss), runs unauthenticated AFP FPGetSrvrInfo/DSI GetStatus, and checks active session health.",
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
                description: "One-shot bounded live AppleTalk packet capture & protocol dissection (AARP, RTMP, ZIP, NBP, ATP, ASP/AFP, PAP, AEP, ADSP, DDP) with credential redaction. For continuous background capture across multiple tool calls, use service_start(kind:'packet_monitor') + talk_packets.",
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
                description: "Query, filter, paginate, or drill into the live 2,000-packet Packet Monitor ring buffer. Pass packet_id (numeric or 'selected' for the packet clicked in AfterTalkGUI) for full decoded field details and redacted hex dump.",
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
                description: "Stateless AppleTalk protocol dissector: decode raw hex or base64 Ethernet/802.3 SNAP frame or DDP datagram bytes via AppleTalkPacketDecoder.",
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
                description: "Connect and authenticate an AFP session (reusing saved/Keychain credentials or an existing AfterTalkGUI session) and optionally open an initial volume.",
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
                description: "Close open volumes and cleanly disconnect an AFP session (CloseSess).",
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
                description: "List, open, close, or inspect volume statistics (capacity/free bytes) on an AFP session.",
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
                description: "List entries in an AFP folder, local directory, HFS disk image (.dsk/.img/.smi), or Classic Mac archive (.sit/.sitx/.bin/.hqx) using unified FileTarget. Accepts both '/' and HFS ':' path separators.",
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
                description: "Get full metadata, data/resource fork sizes, HFS Type/Creator, FinderInfo flags, dates, and optional recursive directory size for any FileTarget.",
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
                description: "Read data or resource fork bytes from any FileTarget (AFP, local, disk_image, archive) with automatic MacRoman + CR conversion for TEXT files.",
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
                description: "Create or overwrite a remote AFP file's data fork (auto-converting UTF-8/LF -> MacRoman/CR for TEXT), optional Type/Creator, and optional create_parents auto-mkdir.",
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
                description: "Dual-fork + FinderInfo copy/upload/download/extract between any two FileTargets (e.g. local <-> AFP, or extract directly from .sit/.hqx/.bin/.dsk/.img onto a Classic Mac AFP volume!).",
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
            ), mutating: true) { args, _ in
                guard let srcVal = args["source"], let dstVal = args["destination"],
                      let src = decodeOpt(FileTarget.self, srcVal),
                      let dst = decodeOpt(FileTarget.self, dstVal) else {
                    throw AfterTalkMCPError.invalidArgument("'source' and 'destination' must be valid FileTarget objects.")
                }
                let val = try await backend.transferFile(
                    source: src,
                    destination: dst,
                    preserveMetadata: args["preserve_metadata"]?.boolValue ?? true,
                    createParents: args["create_parents"]?.boolValue ?? true,
                    clearHasBeenInited: args["clear_has_been_inited"]?.boolValue ?? true
                )
                return MCPValueCodec.result(val)
            }

            await add(Tool(
                name: "afp_manage_entry",
                description: "Create folder (mkdir), rename, move, copy, or delete (optionally recursive) on an AFP volume.",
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
                description: "Detect Classic Mac Type/Creator (FileTypeDetector), set Type/Creator on a file, or query an AFP volume Desktop Database (DTDB).",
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
                description: "List Classic Mac resource fork types, IDs, names, and byte lengths from any FileTarget (streaming on AFP without downloading the full fork).",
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
                description: "Read and decode a specific Classic Mac resource (type + ID): decodes TEXT/STR/STR#/vers/SIZE/styl, renders PICT to PNG ImageContent, and decodes Macintosh snd resources to WAV AudioContent.",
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
                description: "Extract a Classic Mac file's custom resource icon or Desktop DB icon (ICN#/icl4/icl8/ics#/ics4/ics8) and return it as a PNG ImageContent block.",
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
                description: "Export any Classic Mac FileTarget (preserving data fork, resource fork, and FinderInfo) to a local MacBinary (.bin) or BinHex 4.0 (.hqx) archive.",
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
                description: "Discover AppleTalk printers (LaserWriter, ImageWriter, LQ, DeskWriter, StyleWriter) via NBP and query live PAP status, or query one specific printer.",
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
                description: "Print a local file (.ps, .pdf, .txt), inline text, or PostScript payload to a LaserWriter or vintage AppleTalk printer over PAP.",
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
                description: "List all configured and running AfterTalk services (packet_monitor, afp_server, print_server, router, macip, time_server, netboot, retro_proxy, arap, adsp_bridge).",
                inputSchema: objSchema(properties: [
                    "kind": ["type": "string"],
                ]),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { args, _ in
                return MCPValueCodec.result(await backend.listServices(kind: args["kind"]?.stringValue))
            }

            await add(Tool(
                name: "service_start",
                description: "Start a managed AfterTalk service (packet_monitor, afp_server, print_server/lpr/print, router, macip, time_server, netboot, retro_proxy, arap, adsp_bridge). When GUI-attached, delegates to AfterTalkGUI's live service controllers so started services appear live in Monitor windows (and omitting config uses saved GUI settings). For afp_server, config supports server_name, volumes, enable_appletalk, enable_tcp, tcp_port, allow_guest, auth_user, auth_pass, and allow_change_password (enabling FPChangePassword).",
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
                description: "Gracefully stop a running AfterTalk service (supports optional AFP shutdown countdown grace_seconds).",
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
                description: "Fetch the full live typed status snapshot for a managed AfterTalk service (RouterSnapshot, MacIPGatewaySnapshot, AFP sessions, print jobs, NetBoot clients, proxy stats, ARAP sessions, time stats).",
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
                description: "Execute a service-specific control action (afp_server: broadcast_message/disconnect_session; packet_monitor: clear/set_filters/select_packet; print_server: list_jobs; arap: disconnect_client).",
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
                description: "Inspect local P2P Ed25519 identity (peer code & fingerprint — never private keys), relay status, Trusted Peers, pending requests, and optional live online Nostr Directory search.",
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
                description: "Enable/disable P2P Trusted Peers and update visibility ('unlisted'|'discoverable'|'public'), display name, zone, or relay settings.",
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
                description: "Unified P2P peer lifecycle & ACL tool: create invite links, request trust, connect to Public nodes, approve/ignore/cancel/revoke/block peers (by aft1... ID or short fingerprint prefix), and update permissions or per-share ACLs.",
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
                description: "List active AfterTalk OS volume mounts and platform health (macOS FSKit/Helper or Linux /dev/fuse + fusermount3).",
                inputSchema: objSchema(properties: [:]),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { _, _ in
                return MCPValueCodec.result(await backend.listMounts())
            }

            await add(Tool(
                name: "mount_volume",
                description: "Mount an AFP volume natively via Linux FUSE 3 (AFPFuse) or macOS FSKit.",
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
                description: "Unmount an active AfterTalk FUSE or FSKit volume mount.",
                inputSchema: objSchema(
                    properties: ["mount_point": ["type": "string"]],
                    required: ["mount_point"]
                ),
                annotations: [.destructive, .idempotent, .closedWorld]
            ), mutating: true) { args, _ in
                return MCPValueCodec.result(try await backend.unmountVolume(mountPoint: try reqString(args, "mount_point")))
            }
        }

        // MARK: - Profile: remote (Program Linking / PPC Toolbox Remote Apple Events)

        if profiles.contains(.remote) {
            await add(Tool(
                name: "ppc_list_ports",
                description: "List running linkable applications on a Classic Mac via Program Linking / PPC Toolbox (ADSP or Mac OS 9 eppc:// TCP 3031) using IPCListPorts.",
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
                description: "Fetch and parse a Classic Mac application's Apple Event terminology dictionary via GetAETE ('ascr'/'gdte'), revealing its exact supported suites, commands, parameters, and classes.",
                inputSchema: objSchema(
                    properties: [
                        "target": ["type": "string"],
                        "port_name": ["type": "string", "description": "Linkable application port name from ppc_list_ports (e.g. 'Finder', 'SimpleText')."],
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
                description: "Send a Remote Apple Event over Program Linking (oapp, odoc, quit, shut, rest, slep, empt, or any 4CC event_class/event_id discovered via ppc_get_dictionary) and return the decoded AEDesc reply.",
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
        }

        // MARK: - Profile: gui (Generic Platinum GUI State & Control Bridge)

        if profiles.contains(.gui) {
            await add(Tool(
                name: "gui_get_state",
                description: "Read any slice (or the full MCPInspectable tree) of the running AfterTalkGUI AppState: focused window, open Finder/DiskImage windows & selected items, Chooser, active alerts/notices, helper diagnostics, settings, and all live services.",
                inputSchema: objSchema(properties: [
                    "path": ["type": "string", "description": "Optional JSON-pointer/dotted path (e.g. 'focused', 'windows', 'windows/0/selection', 'chooser', 'settings', 'diagnostics', 'packet_monitor')."],
                ]),
                annotations: [.readOnly, .idempotent, .closedWorld]
            )) { args, _ in
                return MCPValueCodec.result(try await backend.guiGetState(path: args["path"]?.stringValue))
            }

            await add(Tool(
                name: "gui_dispatch",
                description: "Dispatch a generic GUIAction onto the running AfterTalkGUI (open_window, focus_window, close_window, navigate, select, refresh, patch_settings, set_view, dismiss_alert).",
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
                description: "Capture a live Platinum window framebuffer from the running AfterTalkGUI as a PNG ImageContent block.",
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
            "description": "Optional TransportSpec: {type: 'tcp'|'ethertalk'|'ltoudp'|'aurp'|'tashtalk'|'p2p'|'bonjour'|'slp', host?, port?, interface?, ltoudp_group?, aurp_peer?, serial_device?, peer_id?, local_node?}.",
        ])
    }

    private static func credentialSchema() -> Value {
        .object([
            "type": "object",
            "description": "Optional CredentialRef: {mode: 'guest'|'saved'|'env'|'keychain', username?, password_env?, volume_password_env?}.",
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
