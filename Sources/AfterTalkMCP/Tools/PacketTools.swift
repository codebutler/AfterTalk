// PacketTools.swift
// AfterTalkMCP
//
// The tools that capture and decode AppleTalk packets (`talk_sniff`, `talk_packets`, `talk_decode_packet`).

#if !os(WASI)
import Foundation
import MCP

/// `talk_sniff`: captures packets for a moment and decodes them.
struct TalkSniffTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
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
}

/// `talk_packets`: searches the packets that the Packet Monitor has captured.
struct TalkPacketsTool: MCPToolHandler {
    let backend: any AfterTalkMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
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
}

/// `talk_decode_packet`: decodes one packet that the caller passes in.
struct TalkDecodePacketTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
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
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let val = try standalone.decodeRawPacket(
            data: try reqString(args, "data"),
            layer: args["layer"]?.stringValue ?? "ethernet_frame",
            redactCredentials: args["redact_credentials"]?.boolValue ?? true
        )
        return MCPValueCodec.result(val)
    }
}

/// Whether packets for the current call have their credentials masked. Turning that off shows
/// passwords typed on other computers, which a read-only client may not see.
func redactsCredentials(_ args: [String: Value]) -> Bool {
    (args["redact_credentials"]?.boolValue ?? true) || !MCPStoredSecrets.areAllowed
}
#endif
