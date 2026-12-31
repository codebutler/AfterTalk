// MCPToolRegistrar+TalkAndPackets.swift
// AfterTalkMCP
//
// Registers AppleTalk discovery, diagnostics, network time query, and packet
// inspector tools (`talk_*`, `time_query`) under the `core` capability profile.

#if !os(WASI)
import AfterTalkDaemon
import Foundation
import AppleTalkCore
import MCP

extension MCPToolRegistrar {
    static func registerTalkAndPackets(_ ctx: Context) async {
        let backend = ctx.backend
        let standalone = ctx.standalone

        await ctx.add(Tool(
            name: "talk_list_interfaces",
            description: "List host Ethernet interfaces (with default route & BPF/XPC status) and USB serial devices (for TashTalk LocalTalk and ARAP dial-in). Optionally probes serial devices via TashTalk v2 Self-ID (0x04) when probe_tashtalk=true. Host-only; requires no software on any remote Mac. Call first when choosing an interface for AppleTalk operations.",
            inputSchema: objSchema(properties: [
                "probe_tashtalk": ["type": "boolean", "description": "Probe attached USB serial devices via TashTalk v2 Self-ID (0x04) to identify LocalTalk bridges and firmware versions (default false)."],
            ]),
            annotations: [.readOnly, .idempotent, .closedWorld]
        )) { args, _ in
            var value = await standalone.listInterfaces()
            if args["probe_tashtalk"]?.boolValue == true {
                let bridges = await TashTalkDiscovery.discoverDevices()
                let encoded: [Value] = bridges.map { bridge in
                    .object([
                        "path": .string(bridge.device.path),
                        "name": .string(bridge.device.name),
                        "display_label": .string(bridge.displayLabel),
                        "firmware_version": .string(bridge.selfID.displayVersion),
                        "raw_identifier": .string("\(bridge.selfID.magic)\(bridge.selfID.rawVersion)"),
                    ])
                }
                if case .object(var dict) = value {
                    dict["tashtalk_bridges"] = .array(encoded)
                    value = .object(dict)
                }
            }
            return MCPValueCodec.result(value)
        }

        await ctx.add(Tool(
            name: "talk_zones",
            description: "Discover AppleTalk router and zones via RTMP/ZIP (GetNetInfo, GetMyZone, GetZoneList / GetLocalZones). Requires only an AppleTalk router or network segment on the selected transport; no special guest software required.",
            inputSchema: objSchema(properties: [
                "transport": transportSchema(),
                "local_only": ["type": "boolean", "description": "Return only zones on the local cable (ZIP GetLocalZones)."],
                "timeout_seconds": ["type": "number", "description": "Discovery timeout in seconds (default 2.0)."],
            ]),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let val = try await standalone.listZones(
                transport: try decodeOpt(TransportSpec.self, args["transport"]),
                localOnly: args["local_only"]?.boolValue ?? false,
                timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 2.0)
            )
            return MCPValueCodec.result(val)
        }

        await ctx.add(Tool(
            name: "talk_discover",
            description: "Unified InterPoll NBP + Bonjour (_afpovertcp._tcp) + SLP (UDP 427) + Saved Servers + P2P discovery. Start here to map available Classic Macs and see what is enabled on each one: use nbp_type='=' to discover all entity types including AFPServer (File Sharing), PPCToolBox (Program Linking), 'MLS 2.0' (Apple Network Assistant), LaserWriter (printers), TimeLord, and Workstation. Requires only AppleTalk or TCP/IP networking on the remote Mac.",
            inputSchema: objSchema(properties: [
                "transport": transportSchema(),
                "nbp_object": ["type": "string", "description": "NBP object filter (default '=')."],
                "nbp_type": ["type": "string", "description": "NBP type filter ('AFPServer', 'LaserWriter', 'PPCToolBox', 'MLS 2.0', or '=' for all)."],
                "zone": ["type": "string", "description": "AppleTalk zone filter (default '*')."],
                "probe_afp": ["type": "boolean", "description": "Probe discovered TCP AFP servers with DSI GetStatus (default true)."],
                "group_by_machine": ["type": "boolean", "description": "Group results into per-Mac capability cards (default true)."],
                "games_only": ["type": "boolean", "description": "Filter NBP discovery to active Classic Mac AppleTalk LAN game lobbies (Marathon, Bolo, Spectre, NetTrek, MazeWars+, Warcraft II, Myth, Strategic Conquest, etc.)."],
                "timeout_seconds": ["type": "number", "description": "Discovery timeout in seconds (default 3.0)."],
            ]),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let val = try await standalone.discoverNetwork(
                transport: try decodeOpt(TransportSpec.self, args["transport"]),
                nbpObject: args["nbp_object"]?.stringValue,
                nbpType: args["nbp_type"]?.stringValue,
                zone: args["zone"]?.stringValue,
                probeAFP: args["probe_afp"]?.boolValue ?? true,
                groupByMachine: args["group_by_machine"]?.boolValue ?? true,
                timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 3.0),
                gamesOnly: args["games_only"]?.boolValue ?? false
            )
            return MCPValueCodec.result(val)
        }

        await ctx.add(Tool(
            name: "talk_probe",
            description: "Unified single-call Remote Computer Get Info & L2/L3/L7 host probe backed by RemoteHostInspectorService: resolves NBP -> AppleTalk address & AARP MAC + IEEE OUI vendor, runs AEP Echo ping (RTT/loss), runs unauthenticated AFP FPGetSrvrInfo/DSI GetStatus, ANA 0x14->0x01/0x23 status, Timbuktu Pro GetHostInfo, Program Linking IPCListPorts, and PAP printer status (with ImageWriter 2-byte bitmask decoding), optionally runs authenticated deep ANA 0x16 / Finder Apple Event system info, SNTP time, and checks active session health.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "Saved server name, session_id, hostname/IP, AppleTalk net.node[.socket], or NBP name."],
                    "transport": transportSchema(),
                    "checks": ["type": "array", "items": ["type": "string"], "description": "Subset of ['resolve','ping','afp','ana','timbuktu','ppc','pap','finder','time','session','all'] (default: resolve, ping, afp, ana, timbuktu, ppc, pap, session)."],
                    "ping_count": ["type": "integer", "description": "AEP echo packet count (default 3, max 20)."],
                    "payload_size": ["type": "integer", "description": "AEP echo payload bytes (default 32)."],
                    "deep": ["type": "boolean", "description": "Also run authenticated deep system info (ANA 0x16 inventory & Classic Finder Apple Events for OS version, startup disk, mounted volumes, running processes)."],
                    "username": ["type": "string", "description": "Optional username for deep ANA/ARD or Program Linking probe."],
                    "password": ["type": "string", "description": "Optional password for deep ANA/ARD or Program Linking probe."],
                ],
                required: ["target"]
            ),
            annotations: [.readOnly, .idempotent, .openWorld]
        )) { args, _ in
            let val = try await standalone.probeTarget(
                target: try reqString(args, "target"),
                transport: try decodeOpt(TransportSpec.self, args["transport"]),
                checks: args["checks"]?.arrayValue?.compactMap(\.stringValue),
                pingCount: min(20, max(1, args["ping_count"]?.intValue ?? 3)),
                payloadSize: min(512, max(0, args["payload_size"]?.intValue ?? 32)),
                deep: args["deep"]?.boolValue ?? false,
                username: args["username"]?.stringValue,
                password: args["password"]?.stringValue
            )
            return MCPValueCodec.result(val)
        }

        await ctx.add(Tool(
            name: "time_query",
            description: "Query a Classic Mac TimeLord server over AppleTalk ATP (`TimeLord` NBP entity) or an RFC 4330 SNTP/NTP server over UDP (default port 123). Mirrors `aft time query`.",
            inputSchema: objSchema(properties: [
                "protocol": ["type": "string", "enum": ["timelord", "sntp"], "description": "Time protocol to query (default 'timelord', or 'sntp' when host/IP target is provided without AppleTalk transport)."],
                "target": ["type": "string", "description": "SNTP hostname/IP or TimeLord NBP name / AppleTalk net.node.socket (default '=' for TimeLord)."],
                "transport": transportSchema(),
                "zone": ["type": "string", "description": "AppleTalk zone for TimeLord NBP lookup (default '*')."],
                "port": ["type": "integer", "description": "SNTP UDP port (default 123)."],
                "ntp_version": ["type": "integer", "enum": [3, 4], "description": "NTP/SNTP protocol version (default 4)."],
                "local_time": ["type": "boolean", "description": "Interpret TimeLord Mac timestamp as the server's local wall-clock time, which Timelord 1.4 and AfterTalk send (default true). false means GMT."],
                "timeout_seconds": ["type": "number", "description": "Query timeout in seconds (default 3.0)."],
            ]),
            annotations: [.readOnly, .idempotent, .openWorld]
        )) { args, _ in
            let proto = args["protocol"]?.stringValue ?? "timelord"
            let val = try await standalone.queryTime(
                protocolMode: proto,
                target: args["target"]?.stringValue,
                transport: try decodeOpt(TransportSpec.self, args["transport"]),
                zone: args["zone"]?.stringValue,
                port: args["port"]?.intValue.flatMap { UInt16(exactly: $0) },
                ntpVersion: args["ntp_version"]?.intValue.flatMap { UInt8(exactly: $0) },
                localTime: args["local_time"]?.boolValue ?? true,
                timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 3.0)
            )
            return MCPValueCodec.result(val)
        }

        await ctx.add(Tool(
            name: "talk_sniff",
            description: "One-shot bounded live AppleTalk packet capture & protocol dissection (AARP, RTMP, ZIP, NBP, ATP, ASP/AFP, PAP, AEP, ADSP, DDP) with credential redaction. Passive host-side capture; requires no software on remote Macs. For continuous background capture across multiple tool calls, use service_start(kind:'packet_monitor') + talk_packets.",
            inputSchema: objSchema(properties: [
                "transport": transportSchema(),
                "protocols": ["type": "array", "items": ["type": "string"], "description": "Protocol filters (aarp, rtmp, zip, nbp, atp, asp, afp, pap, aep, adsp, ddp)."],
                "max_packets": ["type": "integer", "description": "Maximum packets to capture (default 50, max 500)."],
                "duration_seconds": ["type": "number", "description": "Capture duration in seconds (default 5, max 30)."],
                "include_hex": ["type": "boolean", "description": "Include redacted hex/ASCII dumps (default false)."],
                "redact_credentials": ["type": "boolean", "description": "Mask AFP password/auth bytes (default true). Always on for read-only clients."],
            ]),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let val = try await standalone.sniffPackets(
                transport: try decodeOpt(TransportSpec.self, args["transport"]),
                protocols: args["protocols"]?.arrayValue?.compactMap(\.stringValue),
                maxPackets: min(500, max(1, args["max_packets"]?.intValue ?? 50)),
                durationSeconds: min(30.0, max(0.2, MCPArgument.boundedSeconds(args["duration_seconds"]?.numericDoubleValue ?? 5.0))),
                includeHex: args["include_hex"]?.boolValue ?? false,
                redactCredentials: redactsCredentials(args)
            )
            return MCPValueCodec.result(val)
        }

        await ctx.add(Tool(
            name: "talk_packets",
            description: "Query, filter, paginate, or drill into the host's live 2,000-packet Packet Monitor ring buffer (populated by service_start(kind:'packet_monitor') or the AfterTalk desktop app). Host-only; no remote Mac software required. Pass packet_id (numeric or 'selected' for the packet clicked in AfterTalk) for full decoded field details and redacted hex dump.",
            inputSchema: objSchema(properties: [
                "packet_id": ["type": "string", "description": "Numeric packet ID or 'selected' to inspect the packet selected in AfterTalk."],
                "protocols": ["type": "array", "items": ["type": "string"]],
                "search": ["type": "string", "description": "Substring search matching protocol summary, addresses, or decoded fields."],
                "source": ["type": "string"],
                "destination": ["type": "string"],
                "since_id": ["type": "integer", "description": "Return only packets with id > since_id."],
                "limit": ["type": "integer", "description": "Max packet summaries to return (default 50, max 500)."],
                "include_details": ["type": "boolean", "description": "Include structured decoded field list (default true for single packet, false for lists)."],
                "include_hex": ["type": "boolean", "description": "Include redacted hex/ASCII dump (default true for single packet, false for lists)."],
                "redact_credentials": ["type": "boolean", "description": "Mask AFP credentials (default true). Always on for read-only clients."],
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
                redactCredentials: redactsCredentials(args)
            )
            return MCPValueCodec.result(val)
        }

        await ctx.add(Tool(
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
            let val = try standalone.decodeRawPacket(
                data: try reqString(args, "data"),
                layer: args["layer"]?.stringValue ?? "ethernet_frame",
                redactCredentials: args["redact_credentials"]?.boolValue ?? true
            )
            return MCPValueCodec.result(val)
        }

        await ctx.add(Tool(
            name: "app_update_check",
            description: "Check for a newer AfterTalk release against latest.json and return current vs. latest version, detected install channel, release notes, and channel-appropriate upgrade instructions. Respects AFTERTALK_NO_UPDATE_CHECK=1 and Mac App Store exclusion.",
            inputSchema: objSchema(
                properties: [
                    "channel": ["type": "string", "description": "Optional install channel override (macos-dmg, mac-app-store, debian-apt, arch-aur, linux-appimage, source-build)."],
                    "manifest_url": ["type": "string", "description": "Optional latest.json manifest URL override (https://, http://, or file:/// for testing)."],
                ]
            ),
            annotations: [.readOnly, .openWorld]
        )) { args, _ in
            let val = try await standalone.appUpdateCheck(
                channel: args["channel"]?.stringValue,
                manifestURL: args["manifest_url"]?.stringValue
            )
            return MCPValueCodec.result(val)
        }
    }

    /// Whether packets for the current call have their credentials masked. Turning that off shows
    /// passwords typed on other computers, which a read-only client may not see.
    static func redactsCredentials(_ args: [String: Value]) -> Bool {
        (args["redact_credentials"]?.boolValue ?? true) || !MCPStoredSecrets.areAllowed
    }
}
#endif
