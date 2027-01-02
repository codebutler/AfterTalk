// NetworkTools.swift
// AfterTalkMCP
//
// The tools that look around the network (`talk_*`, `time_query`), and the check for a newer AfterTalk.

#if !os(WASI)
import Foundation
import MCP

/// `talk_list_interfaces`: lists this computer's network and serial ports.
struct TalkListInterfacesTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "talk_list_interfaces",
            description: "List host Ethernet interfaces (with default route & BPF/XPC status) and USB serial devices (for TashTalk LocalTalk and ARAP dial-in). Host-only; requires no software on any remote Mac. Call first when choosing an interface for AppleTalk operations.",
            inputSchema: objSchema(properties: [:]),
            annotations: [.readOnly, .idempotent, .closedWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(await standalone.listInterfaces())
    }
}

/// `talk_zones`: finds the AppleTalk router and its zones.
struct TalkZonesTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "talk_zones",
            description: "Discover AppleTalk router and zones via RTMP/ZIP (GetNetInfo, GetMyZone, GetZoneList / GetLocalZones). Requires only an AppleTalk router or network segment on the selected transport; no special guest software required.",
            inputSchema: objSchema(properties: [
                "transport": transportSchema(),
                "local_only": ["type": "boolean", "description": "Return only zones on the local cable (ZIP GetLocalZones)."],
                "timeout_seconds": ["type": "number", "description": "Discovery timeout in seconds (default 2.0)."],
            ]),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let val = try await standalone.listZones(
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            localOnly: args["local_only"]?.boolValue ?? false,
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 2.0)
        )
        return MCPValueCodec.result(val)
    }
}

/// `talk_discover`: finds servers, printers and other Macs.
struct TalkDiscoverTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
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
}

/// `talk_probe`: finds out what one computer is and which services it offers.
struct TalkProbeTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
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
}

/// `time_query`: asks a time server for the time.
struct TimeQueryTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let transport = try decodeOpt(TransportSpec.self, args["transport"])
        let target = args["target"]?.stringValue
        let val = try await standalone.queryTime(
            protocolMode: args["protocol"]?.stringValue
                ?? StandaloneMCPBackend.defaultTimeProtocol(target: target, transport: transport),
            target: target,
            transport: transport,
            zone: args["zone"]?.stringValue,
            port: try MCPArgument.optionalInteger(args["port"]?.intValue, name: "port", in: 1...UInt16.max),
            ntpVersion: try MCPArgument.optionalInteger(args["ntp_version"]?.intValue, name: "ntp_version", in: 3...4),
            localTime: args["local_time"]?.boolValue ?? true,
            timeoutSeconds: MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 3.0)
        )
        return MCPValueCodec.result(val)
    }
}

/// `app_update_check`: checks for a newer AfterTalk.
struct AppUpdateCheckTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "app_update_check",
            description: "Check for a newer AfterTalk release against latest.json and return current vs. latest version, detected install channel, release notes, and channel-appropriate upgrade instructions. Respects AFTERTALK_NO_UPDATE_CHECK=1 and Mac App Store exclusion.",
            inputSchema: objSchema(
                properties: [
                    "channel": ["type": "string", "description": "Optional install channel override (macos-dmg, mac-app-store, debian-apt, arch-aur, linux-appimage, docker, source-build)."],
                    "manifest_url": ["type": "string", "description": "Optional latest.json manifest URL override (https://, http://, or file:/// for testing)."],
                ]
            ),
            annotations: [.readOnly, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let val = try await standalone.appUpdateCheck(
            channel: args["channel"]?.stringValue,
            manifestURL: args["manifest_url"]?.stringValue
        )
        return MCPValueCodec.result(val)
    }
}
#endif
