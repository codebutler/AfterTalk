// WASIMCPBridge.swift
// AfterTalkGUI
//
// Pure-Swift WebMCP (navigator.modelContext) tool registry and async dispatcher
// running inside WebAssembly against AfterTalk's live virtual EtherTalk Phase 2
// AppleTalkNode, AFPClient/AFPSession, Apple Network Assistant (ANAClient/ANASession),
// AEPPingClient, AppleTalkPacketDecoder, AppleScriptEngine, and Platinum GUI state.
//
// Architecture:
// - Strictly confined to `Sources/AfterTalkGUI/WASI/` so native macOS/Linux targets
//   remain 100% free of `#if os(WASI)` guards.
// - Uses `Codable` (`JSONEncoder`/`JSONDecoder`) with a recursive `WASIJSONValue`
//   compatible with WASI `FoundationEssentials` (zero regex hacks, zero Objective-C
//   `JSONSerialization` dependence).
// - Exports pollable async tool invocation (`startCall` -> `pollCall`) across the
//   WASI C-ABI (`WASIBrowserBridge.swift`) so JS never re-enters WASM synchronously
//   and arbitrarily large payloads (such as base64 PNG screenshots from `ana_screenshot`)
//   transfer cleanly with exact byte sizing.

#if os(WASI)

import Foundation
import AfterTalkClient
import AFPProtocol
import AFPSession
import AppleNetworkAssistant
import AppleScriptEngine
import AppleTalkCore
import PPCToolbox
import Shared
import Utilities

// MARK: - Pure-Swift Codable JSON Value (FoundationEssentials / WASI Safe)

/// Recursive, `Sendable`, `Codable` JSON value used for WebMCP tool schemas,
/// arguments, and structured responses under WASI `FoundationEssentials`.
enum WASIJSONValue: Sendable, Equatable, Codable,
    ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral,
    ExpressibleByNilLiteral
{
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([WASIJSONValue])
    case object([String: WASIJSONValue])

    init(nilLiteral: ()) { self = .null }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(integerLiteral value: Int) { self = .int(value) }
    init(floatLiteral value: Double) { self = .double(value) }
    init(stringLiteral value: String) { self = .string(value) }
    init(arrayLiteral elements: WASIJSONValue...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, WASIJSONValue)...) {
        var dict: [String: WASIJSONValue] = [:]
        dict.reserveCapacity(elements.count)
        for (k, v) in elements { dict[k] = v }
        self = .object(dict)
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([WASIJSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: WASIJSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    var arrayValue: [WASIJSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var objectValue: [String: WASIJSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }
}

// MARK: - MCP Tool Definition & Call Result Wire Models

/// MCP tool behavioral hints aligned with the MCP & WebMCP specifications.
struct WASIMCPToolAnnotations: Codable, Sendable {
    let readOnlyHint: Bool
    let destructiveHint: Bool
    let idempotentHint: Bool
    let openWorldHint: Bool
}

/// Wire-serializable tool descriptor returned by `aftertalk_mcp_tools_json` and
/// registered directly with `navigator.modelContext.registerTool(...)`.
struct WASIMCPToolDescriptor: Codable, Sendable {
    let name: String
    let description: String
    let inputSchema: WASIJSONValue
    let annotations: WASIMCPToolAnnotations
}

/// Single MCP content block (`text` or base64-encoded `image`).
struct WASIMCPContentBlock: Codable, Sendable {
    let type: String
    let text: String?
    let data: String?
    let mimeType: String?

    static func text(_ value: String) -> WASIMCPContentBlock {
        WASIMCPContentBlock(type: "text", text: value, data: nil, mimeType: nil)
    }

    static func imagePNG(_ pngData: Data) -> WASIMCPContentBlock {
        WASIMCPContentBlock(
            type: "image",
            text: nil,
            data: pngData.base64EncodedString(),
            mimeType: "image/png"
        )
    }
}

/// Structured MCP `CallToolResult` JSON returned to the browser WebMCP host.
struct WASIMCPCallResult: Codable, Sendable {
    let content: [WASIMCPContentBlock]
    let isError: Bool

    static func successJSON(_ value: WASIJSONValue, extraContent: [WASIMCPContentBlock] = []) -> WASIMCPCallResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text: String
        if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
            text = str
        } else {
            text = "{}"
        }
        return WASIMCPCallResult(content: [.text(text)] + extraContent, isError: false)
    }

    static func failure(_ message: String) -> WASIMCPCallResult {
        let payload: WASIJSONValue = .object(["error": .string(message)])
        let encoder = JSONEncoder()
        let text = (try? encoder.encode(payload)).flatMap { String(data: $0, encoding: .utf8) } ?? message
        return WASIMCPCallResult(content: [.text(text)], isError: true)
    }
}

/// Internal error type for WASI MCP tool validation and execution.
enum WASIMCPError: Error, LocalizedError {
    case unknownTool(String)
    case disabled
    case readOnlyMode(String)
    case invalidArgument(String)
    case notFound(String)
    case sessionNotFound(String)

    var errorDescription: String? {
        switch self {
        case .unknownTool(let name): return "Unknown MCP tool '\(name)'."
        case .disabled: return "AfterTalk WebMCP is currently turned off. Enable it in MCP Activity or Settings -> MCP."
        case .readOnlyMode(let tool): return "Tool '\(tool)' is blocked because AfterTalk WebMCP is in Read-Only Mode."
        case .invalidArgument(let msg): return msg
        case .notFound(let msg): return msg
        case .sessionNotFound(let id): return "No active session with id '\(id)'."
        }
    }
}

// MARK: - Live WASI MCP Bridge

/// Live in-browser MCP backend wired directly to AfterTalk's WASI virtual EtherTalk Phase 2
/// stack (`WASIVirtualEnvironment.node`), `AFPSession`, `ANAClient`/`ANASession`,
/// `AEPPingClient`, `AppleTalkPacketDecoder`, `AppleScriptInterpreter`, and `AppState`.
@MainActor
final class WASIMCPBridge {
    static let shared = WASIMCPBridge()

    private struct ManagedAFPSession {
        let id: String
        let serverName: String
        let address: AppleTalkAddress
        let session: AFPSession
        let readOnly: Bool
        var openedVolumes: [String]
    }

    private struct ManagedANASession {
        let id: String
        let target: String
        let endpoint: ANAClientEndpoint
        let session: ANASession
    }

    private enum CallState {
        case pending
        case completed(Data)
    }

    private weak var boundAppState: AppState?
    private var nextCallID: Int32 = 1
    private var calls: [Int32: CallState] = [:]

    private var nextAFPSessionNum: Int = 1
    private var afpSessions: [String: ManagedAFPSession] = [:]

    private var nextANASessionNum: Int = 1
    private var anaSessions: [String: ManagedANASession] = [:]

    private init() {}

    /// Binds the live `AppState` during `wasi_gui_init` and updates the tool count on `MCPBridgeService`.
    func attach(appState: AppState) {
        boundAppState = appState
        appState.mcpService.registeredToolCount = toolDescriptors.count
        appState.mcpService.updateStatusLine()
    }

    // MARK: - Tool Catalog

    /// Ordered list of all AfterTalk MCP tools available inside the browser virtual AppleTalk LAN.
    var toolDescriptors: [WASIMCPToolDescriptor] {
        Self.catalog
    }

    /// Encodes `toolDescriptors` as UTF-8 JSON for `aftertalk_mcp_tools_json`.
    func toolsJSONData() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(Self.catalog)) ?? Data("[]".utf8)
    }

    // MARK: - Pollable Async Call Lifecycle

    /// Begins an asynchronous tool invocation and returns a positive `callId` handle.
    func startCall(toolName: String, argsJSON: String, clientName: String) -> Int32 {
        let callID = nextCallID
        nextCallID = nextCallID == Int32.max ? 1 : (nextCallID + 1)
        calls[callID] = .pending

        let effectiveClient = clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "WebMCP"
            : clientName.trimmingCharacters(in: .whitespacesAndNewlines)

        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.executeTool(
                name: toolName,
                argsJSON: argsJSON,
                clientName: effectiveClient
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = (try? encoder.encode(result))
                ?? Data("{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"error\\\":\\\"Failed to encode MCP result\\\"}\"}],\"isError\":true}".utf8)
            self.calls[callID] = .completed(data)
        }

        return callID
    }

    /// Queries call completion status:
    /// - `nil`: unknown `callId`
    /// - `.some(nil)`: still running
    /// - `.some(.some(data))`: ready (`takeResult` removes it once copied)
    func peekCall(id: Int32) -> Data?? {
        guard let state = calls[id] else { return nil }
        switch state {
        case .pending: return .some(nil)
        case .completed(let data): return .some(data)
        }
    }

    /// Consumes and removes a completed call result after copying into caller memory.
    func consumeCall(id: Int32) -> Data? {
        guard case .completed(let data) = calls[id] else { return nil }
        calls.removeValue(forKey: id)
        return data
    }

    // MARK: - Core Tool Dispatcher

    private func executeTool(name: String, argsJSON: String, clientName: String) async -> WASIMCPCallResult {
        let parsedArgs: [String: WASIJSONValue]
        if argsJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parsedArgs = [:]
        } else if let data = argsJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(WASIJSONValue.self, from: data),
                  let obj = decoded.objectValue {
            parsedArgs = obj
        } else {
            let err = "Invalid JSON arguments object for tool '\(name)'."
            boundAppState?.mcpService.recordActivity(
                clientName: clientName,
                operation: name,
                detail: err,
                succeeded: false
            )
            return .failure(err)
        }

        let summary = Self.summarizeArgs(parsedArgs)

        do {
            if let mcp = boundAppState?.mcpService {
                guard mcp.isListening else {
                    throw WASIMCPError.disabled
                }
                if mcp.readOnly && Self.isMutatingCall(tool: name, args: parsedArgs) {
                    throw WASIMCPError.readOnlyMode(name)
                }
            }

            let result = try await dispatch(name: name, args: parsedArgs)
            boundAppState?.mcpService.recordActivity(
                clientName: clientName,
                operation: name,
                detail: summary.isEmpty ? "OK" : summary,
                succeeded: !result.isError
            )
            return result
        } catch {
            let msg = error.localizedDescription
            boundAppState?.mcpService.recordActivity(
                clientName: clientName,
                operation: name,
                detail: summary.isEmpty ? msg : "\(summary) — \(msg)",
                succeeded: false
            )
            return .failure(msg)
        }
    }

    private func dispatch(name: String, args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        switch name {
        case "talk_list_interfaces":
            return await handleTalkListInterfaces()
        case "talk_discover":
            return try await handleTalkDiscover(args: args)
        case "talk_probe":
            return try await handleTalkProbe(args: args)
        case "talk_decode_packet":
            return try handleTalkDecodePacket(args: args)
        case "afp_connect":
            return try await handleAFPConnect(args: args)
        case "afp_disconnect":
            return try await handleAFPDisconnect(args: args)
        case "afp_volumes":
            return try await handleAFPVolumes(args: args)
        case "afp_ls":
            return try await handleAFPLs(args: args)
        case "afp_stat":
            return try await handleAFPStat(args: args)
        case "afp_read_file":
            return try await handleAFPReadFile(args: args)
        case "afp_write_file":
            return try await handleAFPWriteFile(args: args)
        case "afp_manage_entry":
            return try await handleAFPManageEntry(args: args)
        case "ana_discover":
            return try await handleANADiscover(args: args)
        case "ana_command":
            return try await handleANACommand(args: args)
        case "ana_screenshot":
            return try await handleANAScreenshot(args: args)
        case "ana_input":
            return try await handleANAInput(args: args)
        case "ppc_list_ports":
            return try await handlePPCListPorts(args: args)
        case "applescript_run":
            return try await handleAppleScriptRun(args: args)
        case "gui_state":
            return handleGUIState()
        case "gui_action":
            return try handleGUIAction(args: args)
        default:
            throw WASIMCPError.unknownTool(name)
        }
    }

    // MARK: - AppleTalk Tools (`talk_*`)

    private func handleTalkListInterfaces() async -> WASIMCPCallResult {
        let mac = WASIVirtualEnvironment.virtualMAC.map { String(format: "%02x", $0) }.joined(separator: ":")
        let nodeAddr = WASIVirtualEnvironment.node.address.map { "\($0.network).\($0.node)" }
        let payload: WASIJSONValue = .object([
            "runtime": "wasm32-unknown-wasip1",
            "interfaces": .array([
                .object([
                    "name": "wasm0",
                    "description": "Browser Virtual EtherTalk Phase 2 Switch (IEEE 802.3 SNAP)",
                    "mac": .string(mac),
                    "node_address": nodeAddr.map(WASIJSONValue.string) ?? .null,
                    "eth_tx_frames": .int(Int(WASIVirtualEnvironment.ethTxCount)),
                    "eth_rx_frames": .int(Int(WASIVirtualEnvironment.ethRxCount)),
                    "is_default": true,
                ]),
            ]),
        ])
        return .successJSON(payload)
    }

    private func handleTalkDiscover(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let nbpObject = args["nbp_object"]?.stringValue ?? "="
        let nbpType = args["nbp_type"]?.stringValue ?? "="
        let zone = args["zone"]?.stringValue ?? "*"
        let groupByMachine = args["group_by_machine"]?.boolValue ?? true
        let timeoutSec = min(10.0, max(0.3, args["timeout_seconds"]?.doubleValue ?? 1.5))

        let node = WASIVirtualEnvironment.node
        _ = try await node.start()

        // When a local router advertises multiple zones (e.g., bridged P2P peers on `wasm0`)
        // and the caller requested wildcard zone `"*"`, query every discovered zone so remote
        // P2P servers are returned immediately via NBP `BrRq -> FwdReq -> LkUp`.
        var queryZones: [String] = [zone]
        if zone == "*", node.router != nil {
            if let zoneRes = try? await node.discoverRouterAndZones(
                probeTimeout: .milliseconds(200),
                queryTimeout: .milliseconds(450)
            ), !zoneRes.zones.isEmpty {
                queryZones = zoneRes.zones
            } else if let known = boundAppState?.nbpBrowser.availableZones, !known.isEmpty {
                queryZones = known
            }
        }

        let perZoneMs = max(350, Int((timeoutSec * 1000.0 / Double(max(1, queryZones.count))).rounded()))
        var liveTuples: [(tuple: NBPTuple, resolvedZone: String)] = []
        for qz in queryZones {
            let found = (try? await node.lookup(
                object: nbpObject,
                type: nbpType,
                zone: qz,
                timeout: .milliseconds(perZoneMs),
                interval: .milliseconds(min(350, max(150, perZoneMs / 2))),
                limit: 128
            )) ?? []
            for t in found {
                let rz = (t.zone == "*" && qz != "*") ? qz : t.zone
                liveTuples.append((t, rz))
            }
        }

        // Merge with recently cached NBPBrowseService entries matching the requested filter
        // so servers already discovered on the virtual LAN never flake out between ticks.
        struct EntryRecord {
            let object: String
            let type: String
            let zone: String
            let network: UInt16
            let node: UInt8
            let socket: UInt8
        }

        var merged: [String: EntryRecord] = [:]
        for item in liveTuples {
            let t = item.tuple
            let rz = item.resolvedZone
            let key = "\(t.object.lowercased()):\(t.type.lowercased())@\(rz.lowercased())#\(t.network).\(t.node).\(t.socket)"
            merged[key] = EntryRecord(
                object: t.object,
                type: t.type,
                zone: rz,
                network: t.network,
                node: t.node,
                socket: t.socket
            )
        }

        if let cached = boundAppState?.nbpBrowser.allEntries {
            for e in cached {
                let objMatch = nbpObject == "=" || AppleTalkNameCodec.equalsCaseInsensitive(e.object, nbpObject)
                let typeMatch = nbpType == "=" || AppleTalkNameCodec.equalsCaseInsensitive(e.type, nbpType)
                let zoneMatch = zone == "*" || AppleTalkNameCodec.equalsCaseInsensitive(e.zone, zone)
                guard objMatch && typeMatch && zoneMatch else { continue }
                let key = "\(e.object.lowercased()):\(e.type.lowercased())@\(e.zone.lowercased())#\(e.network).\(e.node).\(e.socket)"
                if merged[key] == nil {
                    merged[key] = EntryRecord(
                        object: e.object,
                        type: e.type,
                        zone: e.zone,
                        network: e.network,
                        node: e.node,
                        socket: e.socket
                    )
                }
            }
        }

        let sorted = merged.values.sorted { lhs, rhs in
            if lhs.object.lowercased() != rhs.object.lowercased() {
                return lhs.object.lowercased() < rhs.object.lowercased()
            }
            return lhs.type.lowercased() < rhs.type.lowercased()
        }

        let entriesJSON: [WASIJSONValue] = sorted.map { e in
            .object([
                "object": .string(e.object),
                "type": .string(e.type),
                "zone": .string(e.zone),
                "nbp_name": .string("\(e.object):\(e.type)@\(e.zone)"),
                "network": .int(Int(e.network)),
                "node": .int(Int(e.node)),
                "socket": .int(Int(e.socket)),
                "address": .string("\(e.network).\(e.node).\(e.socket)"),
                "interface": "wasm0",
            ])
        }

        var response: [String: WASIJSONValue] = [
            "interface": "wasm0",
            "node_address": node.address.map { .string("\($0.network).\($0.node)") } ?? .null,
            "count": .int(sorted.count),
            "entities": .array(entriesJSON),
        ]

        if groupByMachine {
            var byNode: [String: (name: String, network: UInt16, node: UInt8, zone: String, services: [WASIJSONValue])] = [:]
            for e in sorted {
                let nodeKey = "\(e.network).\(e.node)"
                let svc: WASIJSONValue = .object([
                    "object": .string(e.object),
                    "type": .string(e.type),
                    "socket": .int(Int(e.socket)),
                    "nbp_name": .string("\(e.object):\(e.type)@\(e.zone)"),
                ])
                if var existing = byNode[nodeKey] {
                    existing.services.append(svc)
                    // Prefer AFPServer or MLS 2.0 object name as primary machine label
                    if e.type.caseInsensitiveCompare("AFPServer") == .orderedSame {
                        existing.name = e.object
                    }
                    byNode[nodeKey] = existing
                } else {
                    byNode[nodeKey] = (e.object, e.network, e.node, e.zone, [svc])
                }
            }
            let machinesJSON: [WASIJSONValue] = byNode.values
                .sorted { $0.name.lowercased() < $1.name.lowercased() }
                .map { m in
                    .object([
                        "name": .string(m.name),
                        "network": .int(Int(m.network)),
                        "node": .int(Int(m.node)),
                        "address": .string("\(m.network).\(m.node)"),
                        "zone": .string(m.zone),
                        "services": .array(m.services),
                    ])
                }
            response["machines"] = .array(machinesJSON)
        }

        return .successJSON(.object(response))
    }

    private func handleTalkProbe(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let target = try reqString(args, "target")
        let requestedChecks = Set(
            (args["checks"]?.arrayValue?.compactMap(\.stringValue) ?? ["resolve", "ping", "afp"])
                .map { $0.lowercased() }
        )
        let pingCount = min(10, max(1, args["ping_count"]?.intValue ?? 3))
        let payloadSize = min(512, max(0, args["payload_size"]?.intValue ?? 32))

        let resolved = try await resolveAppleTalkTarget(target, defaultType: "AFPServer")
        var out: [String: WASIJSONValue] = [
            "target": .string(target),
            "interface": "wasm0",
            "resolved": .object([
                "name": .string(resolved.name),
                "type": .string(resolved.type),
                "zone": .string(resolved.zone),
                "address": .string("\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"),
                "network": .int(Int(resolved.address.network)),
                "node": .int(Int(resolved.address.node)),
                "socket": .int(Int(resolved.address.socket)),
            ]),
        ]

        if requestedChecks.contains("ping") {
            let io = WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: AEPConstants.defaultClientSocket)
            do {
                try await io.open(interface: "wasm0", promiscuous: true)
                let client = AEPPingClient(io: io)
                let cfg = AEPPingConfiguration(
                    count: pingCount,
                    interval: .milliseconds(150),
                    timeout: .milliseconds(1500),
                    payloadSize: payloadSize,
                    sourceSocket: AEPConstants.defaultClientSocket
                )
                let echoTarget = AppleTalkAddress(
                    network: resolved.address.network,
                    node: resolved.address.node,
                    socket: AEPConstants.echoerSocket
                )
                var replies: [AEPPingReply] = []
                for try await reply in client.pingStream(target: echoTarget, configuration: cfg) {
                    replies.append(reply)
                }
                await io.close()
                let stats = AEPPingStatistics(target: echoTarget, replies: replies)
                out["ping"] = .object([
                    "transmitted": .int(stats.transmitted),
                    "received": .int(stats.received),
                    "packet_loss_percent": .double(stats.packetLossPercent),
                    "min_rtt_ms": stats.minRTTMilliseconds.map(WASIJSONValue.double) ?? .null,
                    "avg_rtt_ms": stats.avgRTTMilliseconds.map(WASIJSONValue.double) ?? .null,
                    "max_rtt_ms": stats.maxRTTMilliseconds.map(WASIJSONValue.double) ?? .null,
                ])
            } catch {
                await io.close()
                out["ping"] = .object(["error": .string(error.localizedDescription)])
            }
        }

        if requestedChecks.contains("afp") {
            let transport = WASIVirtualEnvironment.shared.makeAFPTransport(to: resolved.address)
            do {
                try await transport.connect()
                let statusData = try await transport.getServerStatus()
                let info = try AFPServerInfo(data: statusData)
                await transport.disconnect()
                out["afp"] = .object([
                    "server_name": .string(info.serverName),
                    "machine_type": .string(info.machineType),
                    "afp_versions": .array(info.afpVersions.map(WASIJSONValue.string)),
                    "uams": .array(info.uamList.map(WASIJSONValue.string)),
                    "supports_copy_file": .bool(info.serverFlags.contains(.supportsCopyFile)),
                    "supports_server_messages": .bool(info.serverFlags.contains(.supportsServerMessages)),
                ])
            } catch {
                await transport.disconnect()
                out["afp"] = .object(["error": .string(error.localizedDescription)])
            }
        }

        return .successJSON(.object(out))
    }

    private func handleTalkDecodePacket(args: [String: WASIJSONValue]) throws -> WASIMCPCallResult {
        let raw = try reqString(args, "data")
        let layer = (args["layer"]?.stringValue ?? "ethernet_frame").lowercased()
        let bytes = try Self.decodeHexOrBase64(raw)

        let decoded: DecodedAppleTalkPacket
        if layer == "ddp_datagram" {
            guard bytes.count >= 5 else {
                throw WASIMCPError.invalidArgument("DDP datagram must be at least 5 bytes.")
            }
            let dgram = AppleTalkDatagram(
                sourceNet: 0,
                sourceNode: 0,
                sourceSocket: 0,
                destinationNet: 0,
                destinationNode: 0,
                destinationSocket: 0,
                protocolType: bytes[0],
                payload: Data(bytes.dropFirst())
            )
            decoded = AppleTalkPacketDecoder.decodeDatagram(dgram, interface: "wasm0")
        } else {
            guard let frameDecoded = AppleTalkPacketDecoder.decodeFrame(bytes, interface: "wasm0") else {
                throw WASIMCPError.invalidArgument("Bytes do not form a valid EtherTalk Phase 2 / 802.3 SNAP frame.")
            }
            decoded = frameDecoded
        }

        let detailsJSON: [WASIJSONValue] = decoded.details.map { pair in
            .object(["field": .string(pair.field), "value": .string(pair.value)])
        }

        return .successJSON(.object([
            "protocol": .string(decoded.protocolKind.displayLabel),
            "source": .string(decoded.sourceAddress),
            "destination": .string(decoded.destinationAddress),
            "source_mac": decoded.sourceMAC.map(WASIJSONValue.string) ?? .null,
            "destination_mac": decoded.destinationMAC.map(WASIJSONValue.string) ?? .null,
            "length": .int(decoded.length),
            "summary": .string(decoded.summary),
            "details": .array(detailsJSON),
        ]))
    }

    // MARK: - AFP Client Tools (`afp_*`)

    private func handleAFPConnect(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let targetSpec = args["saved_server"]?.stringValue
            ?? args["server"]?.stringValue
            ?? args["target"]?.stringValue
            ?? args["transport"]?.objectValue?["host"]?.stringValue
            ?? WASIVirtualEnvironment.shared.hostedServerName
        let displayServerOverride = args["server_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        let resolved = try await resolveAppleTalkTarget(targetSpec, defaultType: "AFPServer")
        let effectiveServerName = (displayServerOverride?.isEmpty == false) ? displayServerOverride! : resolved.name
        let readOnly = args["read_only"]?.boolValue ?? (boundAppState?.mcpService.readOnly ?? false)
        let requestedVolume = args["volume"]?.stringValue
        let openInGUI = args["open_in_gui"]?.boolValue ?? false

        let creds = args["credentials"]?.objectValue
        let username = creds?["username"]?.stringValue
        let password = creds?["password"]?.stringValue
        let explicitMode = creds?["mode"]?.stringValue?.lowercased()
        let useRegisteredLogin = (explicitMode != "guest") && (username?.isEmpty == false)

        let transport = WASIVirtualEnvironment.shared.makeAFPTransport(to: resolved.address)
        let config = AFPSessionConfig(
            transport: .etherTalk(interface: "wasm0"),
            username: useRegisteredLogin ? username : nil,
            password: useRegisteredLogin ? password : nil,
            initialVolume: requestedVolume,
            readOnly: readOnly
        )
        let session = AFPSession(config: config, transport: transport)

        do {
            try await session.connect()
            if useRegisteredLogin, let u = username, !u.isEmpty {
                try await session.login(
                    username: u, password: password ?? "",
                    allowCleartext: creds?["allow_cleartext_password"]?.boolValue ?? false
                )
            } else {
                try await session.loginGuest()
            }

            let volumes = try await session.listVolumes()
            var openedVolumes: [String] = []
            if let vol = requestedVolume, !vol.isEmpty {
                try await session.openVolume(vol)
                openedVolumes.append(vol)
            }

            let sid = "afp-\(nextAFPSessionNum)"
            nextAFPSessionNum += 1
            afpSessions[sid] = ManagedAFPSession(
                id: sid,
                serverName: effectiveServerName,
                address: resolved.address,
                session: session,
                readOnly: readOnly,
                openedVolumes: openedVolumes
            )

            var openedInGUI = false
            if openInGUI, let appState = boundAppState, let vol = requestedVolume ?? volumes.first?.name {
                let guiTransport = WASIVirtualEnvironment.shared.makeAFPTransport(to: resolved.address)
                let guiClient = AFPClient(transport: guiTransport)
                do {
                    try await guiClient.connect()
                    if useRegisteredLogin, let u = username, !u.isEmpty {
                        try await guiClient.login(
                            username: u, password: password ?? "",
                            allowCleartext: creds?["allow_cleartext_password"]?.boolValue ?? false
                        )
                    } else {
                        try await guiClient.loginGuest()
                    }
                    let vid = try await guiClient.openVolume(name: vol)
                    let browser = BrowserSession(
                        client: guiClient,
                        volumeID: vid,
                        volumeName: vol,
                        serverName: resolved.name,
                        ownsVolume: true,
                        isReadOnly: readOnly
                    )
                    browser.onError = { [weak appState] msg in
                        appState?.showError(title: "Error", message: msg)
                    }
                    appState.browserSessions.append(browser)
                    browser.refresh()
                    openedInGUI = true
                } catch {
                    await guiClient.disconnect()
                }
            }

            return .successJSON(.object([
                "session_id": .string(sid),
                "server_name": .string(effectiveServerName),
                "address": .string("\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"),
                "read_only": .bool(readOnly),
                "volumes": .array(volumes.map { v in
                    .object(["name": .string(v.name), "has_password": .bool(v.hasPassword)])
                }),
                "opened_volume": openedVolumes.first.map(WASIJSONValue.string) ?? .null,
                "opened_in_gui": .bool(openedInGUI),
            ]))
        } catch {
            await session.disconnect()
            throw error
        }
    }

    private func handleAFPDisconnect(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let sid = try reqString(args, "session_id")
        guard let managed = afpSessions.removeValue(forKey: sid) else {
            throw WASIMCPError.sessionNotFound(sid)
        }
        await managed.session.disconnect()
        return .successJSON(.object([
            "session_id": .string(sid),
            "disconnected": true,
        ]))
    }

    private func handleAFPVolumes(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let sid = try reqString(args, "session_id")
        let action = (try reqString(args, "action")).lowercased()
        guard let managed = afpSessions[sid] else {
            throw WASIMCPError.sessionNotFound(sid)
        }

        switch action {
        case "list":
            let vols = try await managed.session.listVolumes()
            return .successJSON(.object([
                "session_id": .string(sid),
                "volumes": .array(vols.map { v in
                    .object(["name": .string(v.name), "has_password": .bool(v.hasPassword)])
                }),
            ]))

        case "open":
            let vol = try reqString(args, "volume")
            try await managed.session.openVolume(vol)
            if var fresh = afpSessions[sid],
               !fresh.openedVolumes.contains(where: { $0.caseInsensitiveCompare(vol) == .orderedSame }) {
                fresh.openedVolumes.append(vol)
                afpSessions[sid] = fresh
            }
            return .successJSON(.object([
                "session_id": .string(sid),
                "volume": .string(vol),
                "opened": true,
            ]))

        case "close":
            let vol = try reqString(args, "volume")
            try await managed.session.closeVolume(vol)
            if var fresh = afpSessions[sid] {
                fresh.openedVolumes.removeAll { $0.caseInsensitiveCompare(vol) == .orderedSame }
                afpSessions[sid] = fresh
            }
            return .successJSON(.object([
                "session_id": .string(sid),
                "volume": .string(vol),
                "closed": true,
            ]))

        case "stats":
            let vol = args["volume"]?.stringValue
            let stats = try await managed.session.getVolumeStats(vol)
            return .successJSON(.object([
                "session_id": .string(sid),
                "volume": .string(stats.name.isEmpty ? (vol ?? managed.openedVolumes.first ?? "") : stats.name),
                "total_bytes": .int(Int(clamping: stats.totalBytes)),
                "free_bytes": .int(Int(clamping: stats.freeBytes)),
                "block_size": .int(Int(stats.blockSize)),
                "read_only": .bool(stats.attributes.contains(.readOnly)),
            ]))

        default:
            throw WASIMCPError.invalidArgument("Unsupported afp_volumes action '\(action)'. Expected list, open, close, or stats.")
        }
    }

    private func handleAFPLs(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let (managed, volume, path, ephemeral) = try await resolveAFPSessionAndPath(args: args)
        defer {
            if ephemeral {
                let s = managed.session
                Task { await s.disconnect() }
            }
        }

        let includeHidden = args["include_hidden"]?.boolValue ?? false
        let normalizedPath = Self.normalizeAFPPath(path)
        let relPath = Self.afpRelativePath(normalizedPath)
        let listing = try await managed.session.listDirectory(relPath.isEmpty ? nil : relPath)
        let filtered = listing.items.filter { item in
            if includeHidden { return true }
            return !item.isSystemFolder && !(item.finderInfo?.finderFlags.contains(.isInvisible) ?? false)
        }

        return .successJSON(.object([
            "session_id": ephemeral ? .null : .string(managed.id),
            "server_name": .string(managed.serverName),
            "volume": .string(volume),
            "path": .string(normalizedPath.isEmpty ? "/" : normalizedPath),
            "directory_id": .int(Int(listing.directoryID)),
            "count": .int(filtered.count),
            "entries": .array(filtered.map(Self.encodeAFPFileInfo)),
        ]))
    }

    private func handleAFPStat(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let (managed, volume, path, ephemeral) = try await resolveAFPSessionAndPath(args: args)
        defer {
            if ephemeral {
                let s = managed.session
                Task { await s.disconnect() }
            }
        }

        let normalizedPath = Self.normalizeAFPPath(path)
        let relPath = Self.afpRelativePath(normalizedPath)
        let info = try await managed.session.getFileInfo(relPath)
        return .successJSON(.object([
            "session_id": ephemeral ? .null : .string(managed.id),
            "server_name": .string(managed.serverName),
            "volume": .string(volume),
            "path": .string(normalizedPath.isEmpty ? "/" : normalizedPath),
            "entry": Self.encodeAFPFileInfo(info),
        ]))
    }

    private func handleAFPReadFile(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let (managed, volume, path, ephemeral) = try await resolveAFPSessionAndPath(args: args)
        defer {
            if ephemeral {
                let s = managed.session
                Task { await s.disconnect() }
            }
        }

        let normalizedPath = Self.normalizeAFPPath(path)
        let relPath = Self.afpRelativePath(normalizedPath)
        guard !relPath.isEmpty else {
            throw WASIMCPError.invalidArgument("Provide a file path to read.")
        }

        let fork = (args["fork"]?.stringValue ?? "data").lowercased()
        let encoding = (args["encoding"]?.stringValue ?? "auto").lowercased()
        let offset = max(0, args["offset"]?.intValue ?? 0)
        let requestedLen = args["length"]?.intValue

        let info = try await managed.session.getFileInfo(relPath)
        let rawBytes: Data
        if fork == "resource" {
            rawBytes = try await managed.session.downloadResourceFork(relPath)
        } else {
            let downloaded = try await managed.session.download(relPath)
            rawBytes = downloaded.dataFork
        }

        let sliced: Data
        if offset < rawBytes.count {
            let maxLen = min(requestedLen ?? (rawBytes.count - offset), 512 * 1024)
            let end = min(rawBytes.count, offset + max(0, maxLen))
            sliced = rawBytes.subdata(in: offset..<end)
        } else {
            sliced = Data()
        }

        let fileType = info.finderInfo?.fileType.stringValue ?? ""
        let resolvedEncoding: String
        let contentText: String

        if encoding == "base64" || (encoding == "auto" && fork == "resource") {
            resolvedEncoding = "base64"
            contentText = sliced.base64EncodedString()
        } else if encoding == "utf8" {
            resolvedEncoding = "utf8"
            contentText = String(decoding: sliced, as: UTF8.self)
        } else if encoding == "macroman" || (encoding == "auto" && (fileType == "TEXT" || Self.looksLikeText(sliced))) {
            resolvedEncoding = "macroman"
            contentText = (MacRomanCodec.decode(sliced) ?? String(decoding: sliced, as: UTF8.self))
                .replacingOccurrences(of: "\r", with: "\n")
        } else {
            resolvedEncoding = "base64"
            contentText = sliced.base64EncodedString()
        }

        return .successJSON(.object([
            "server_name": .string(managed.serverName),
            "volume": .string(volume),
            "path": .string(normalizedPath),
            "fork": .string(fork),
            "encoding": .string(resolvedEncoding),
            "total_bytes": .int(rawBytes.count),
            "bytes_returned": .int(sliced.count),
            "file_type": .string(fileType),
            "creator": .string(info.finderInfo?.creator.stringValue ?? ""),
            "content": .string(contentText),
        ]))
    }

    private func handleAFPWriteFile(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let sid = try reqString(args, "session_id")
        let path = Self.normalizeAFPPath(try reqString(args, "path"))
        let content = try reqString(args, "content")
        let encoding = (args["encoding"]?.stringValue ?? "macroman").lowercased()
        let fileType = args["file_type"]?.stringValue
        let creator = args["creator"]?.stringValue
        let overwrite = args["overwrite"]?.boolValue ?? false
        let createParents = args["create_parents"]?.boolValue ?? false

        guard let managed = afpSessions[sid] else {
            throw WASIMCPError.sessionNotFound(sid)
        }
        if managed.readOnly {
            throw WASIMCPError.readOnlyMode("afp_write_file")
        }
        if let vol = args["volume"]?.stringValue, !vol.isEmpty {
            try await ensureVolumeOpen(vol, sessionID: sid)
        }

        let payloadData: Data
        switch encoding {
        case "base64":
            guard let decoded = Data(base64Encoded: content) else {
                throw WASIMCPError.invalidArgument("Invalid base64 payload in 'content'.")
            }
            payloadData = decoded
        case "utf8":
            payloadData = Data(content.utf8)
        default:
            let macText = content.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            payloadData = MacRomanCodec.encodeWithReplacement(macText)
        }

        if createParents {
            let comps = path.split(separator: "/").map(String.init)
            if comps.count > 1 {
                var accum = ""
                for dir in comps.dropLast() {
                    accum += "/\(dir)"
                    try? await managed.session.createDirectory(accum)
                }
            }
        }

        if overwrite {
            try? await managed.session.delete(path)
        }

        try await managed.session.upload(payloadData, to: path)
        if let ft = fileType, ft.count == 4, let cr = creator, cr.count == 4 {
            try? await managed.session.setTypeCreator(path, type: ft, creator: cr)
        }

        return .successJSON(.object([
            "session_id": .string(sid),
            "path": .string(path),
            "bytes_written": .int(payloadData.count),
            "encoding": .string(encoding),
        ]))
    }

    private func handleAFPManageEntry(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let sid = try reqString(args, "session_id")
        let action = (try reqString(args, "action")).lowercased()
        let path = Self.normalizeAFPPath(try reqString(args, "path"))

        guard let managed = afpSessions[sid] else {
            throw WASIMCPError.sessionNotFound(sid)
        }
        if managed.readOnly {
            throw WASIMCPError.readOnlyMode("afp_manage_entry")
        }
        if let vol = args["volume"]?.stringValue, !vol.isEmpty {
            try await ensureVolumeOpen(vol, sessionID: sid)
        }

        switch action {
        case "mkdir":
            try await managed.session.createDirectory(path)
            return .successJSON(.object(["session_id": .string(sid), "action": "mkdir", "path": .string(path), "ok": true]))
        case "rename":
            let dst = try reqString(args, "destination")
            try await managed.session.rename(from: path, to: dst)
            return .successJSON(.object(["session_id": .string(sid), "action": "rename", "path": .string(path), "destination": .string(dst), "ok": true]))
        case "delete":
            try await managed.session.delete(path)
            return .successJSON(.object(["session_id": .string(sid), "action": "delete", "path": .string(path), "ok": true]))
        default:
            throw WASIMCPError.invalidArgument("Unsupported afp_manage_entry action '\(action)'. Expected mkdir, rename, or delete.")
        }
    }

    // MARK: - Apple Network Assistant Tools (`ana_*`)

    private func handleANADiscover(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let zone = args["zone"]?.stringValue ?? "*"
        let timeoutSec = min(10.0, max(0.3, args["timeout_seconds"]?.doubleValue ?? 2.0))

        let node = WASIVirtualEnvironment.node
        _ = try await node.start()
        let endpoints = try await ANAClient.discoverClients(
            on: node,
            zone: zone,
            interface: "wasm0",
            timeout: .milliseconds(Int((timeoutSec * 1000.0).rounded())),
            interval: .milliseconds(350)
        )

        let items: [WASIJSONValue] = endpoints.map { ep in
            .object([
                "name": .string(ep.name),
                "nbp_type": .string(ep.nbpType),
                "zone": .string(ep.zone),
                "address": .string(ep.addressString),
                "interface": "wasm0",
            ])
        }
        return .successJSON(.object([
            "count": .int(endpoints.count),
            "workstations": .array(items),
        ]))
    }

    // MARK: - Program Linking / PPC Toolbox (`ppc_*`)

    private func handlePPCListPorts(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let target = try reqString(args, "target")
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitProto = (args["protocol"]?.stringValue ?? "").lowercased()

        // Route `eppc://` URLs or explicit TCP/eppc targets over virtual TCP 3031 (`EPPCClient`),
        // and AppleTalk NBP / `net.node` targets over ADSP (`PPCClient.listPorts`).
        let isEPPC: Bool = {
            if explicitProto == "eppc" || explicitProto == "tcp" { return true }
            if trimmed.lowercased().hasPrefix("eppc://") { return true }
            let parts = trimmed.split(separator: ".")
            if parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) { return true }
            return false
        }()

        let transportLabel: String
        let hostLabel: String
        let ports: [PortInfoRec]

        if isEPPC {
            var hostPort = trimmed
            if hostPort.lowercased().hasPrefix("eppc://") {
                hostPort = String(hostPort.dropFirst("eppc://".count))
            }
            if let slash = hostPort.firstIndex(of: "/") {
                hostPort = String(hostPort[..<slash])
            }
            var host = hostPort
            var port: UInt16 = PPCConstants.defaultEPPCPort
            if let colon = hostPort.lastIndex(of: ":"),
               let parsedPort = UInt16(hostPort[hostPort.index(after: colon)...]) {
                host = String(hostPort[..<colon])
                port = parsedPort
            }
            transportLabel = "eppc://\(host):\(port)"
            hostLabel = host
            ports = try await PlatformBridge.listEPPCPorts(host: host, port: port)
        } else {
            let resolved = try await resolveAppleTalkTarget(trimmed, defaultType: PPCConstants.nbpType)
            let node = WASIVirtualEnvironment.node
            _ = try await node.start()
            transportLabel = "appletalk://\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"
            hostLabel = resolved.name
            ports = try await PPCClient.listPorts(on: resolved.address, using: node)
        }

        let portsJSON: [WASIJSONValue] = ports.map { info in
            .object([
                "name": .string(info.port.name),
                "kind": .string(info.port.kind.summary),
                "auth_required": .bool(info.authRequired),
            ])
        }

        return .successJSON(.object([
            "target": .string(hostLabel),
            "transport": .string(transportLabel),
            "count": .int(ports.count),
            "ports": .array(portsJSON),
        ]))
    }

    private func handleANACommand(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let action = (try reqString(args, "action")).lowercased()
        let target = args["target"]?.stringValue
        let anaSessionID = args["ana_session_id"]?.stringValue
        let params = args["params"]?.objectValue ?? [:]
        let timeoutSec = min(15.0, max(1.0, args["timeout_seconds"]?.doubleValue ?? 4.0))

        if action == "disconnect" {
            guard let id = anaSessionID, let removed = anaSessions.removeValue(forKey: id) else {
                throw WASIMCPError.sessionNotFound(anaSessionID ?? "")
            }
            await removed.session.disconnect()
            return .successJSON(.object(["ana_session_id": .string(id), "disconnected": true]))
        }

        let (managed, isTemp) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            credentials: args["credentials"]?.objectValue,
            timeoutSeconds: timeoutSec,
            keepSession: anaSessionID != nil
        )
        defer {
            if isTemp {
                let s = managed.session
                Task { await s.disconnect() }
            }
        }

        switch action {
        case "status":
            let st = try await managed.session.pollStatus()
            return .successJSON(.object([
                "target": .string(managed.target),
                "computer_name": .string(st.computerName),
                "current_user": .string(st.currentUser),
                "frontmost_application": .string(st.frontmostApplication),
                "activity": .string(st.activity.description),
                "is_screen_locked": .bool(st.isScreenLocked),
                "os_version": .string(st.formattedOSVersion),
                "client_version": .string(st.formattedClientVersion),
            ]))

        case "privileges":
            let priv = try await managed.session.getPrivileges()
            return .successJSON(.object([
                "target": .string(managed.target),
                "raw_privileges": .int(Int(priv.rawValue)),
            ]))

        case "inventory":
            let inv = try await managed.session.fetchInventory()
            return .successJSON(.object([
                "target": .string(managed.target),
                "computer_name": .string(inv.computerName),
                "machine_model": .string(inv.machineModel),
                "cpu": .string(inv.cpuDescription),
                "ram_mb": .int(Int(inv.ramMegabytes)),
                "os_version": .string(inv.osVersion),
                "network_assistant_version": .string(inv.networkAssistantVersion),
                "appletalk_address": .string(inv.appleTalkAddress),
                "screen_width": .int(Int(inv.screenWidth)),
                "screen_height": .int(Int(inv.screenHeight)),
                "frontmost_application": .string(inv.frontmostApplication),
                "running_applications": .array(inv.runningApplications.map(WASIJSONValue.string)),
                "mounted_volumes": .array(inv.mountedVolumes.map(WASIJSONValue.string)),
            ]))

        case "ping":
            let rtt = try await managed.session.ping()
            return .successJSON(.object([
                "target": .string(managed.target),
                "rtt_ms": .double(AEPPingStatistics.milliseconds(from: rtt)),
            ]))

        case "message":
            let title = params["title"]?.stringValue ?? "Message from AfterTalk"
            let body = params["body"]?.stringValue ?? ""
            let code = try await managed.session.sendMessage(body, title: title)
            return .successJSON(.object(["target": .string(managed.target), "status": .string(code.description)]))

        case "lock":
            let msg = params["message"]?.stringValue ?? "Screen locked by Administrator."
            let code = try await managed.session.setScreenLocked(true, message: msg)
            return .successJSON(.object(["target": .string(managed.target), "locked": true, "status": .string(code.description)]))

        case "unlock":
            let code = try await managed.session.setScreenLocked(false)
            return .successJSON(.object(["target": .string(managed.target), "locked": false, "status": .string(code.description)]))

        case "launch":
            let app = params["app"]?.stringValue ?? params["name"]?.stringValue ?? ""
            guard !app.isEmpty else { throw WASIMCPError.invalidArgument("Provide params.app for action 'launch'.") }
            let code = try await managed.session.openApplication(
                app,
                path: params["path"]?.stringValue,
                useExactPath: params["exact_path"]?.boolValue ?? false
            )
            return .successJSON(.object(["target": .string(managed.target), "launched": .string(app), "status": .string(code.description)]))

        case "empty_trash":
            let code = try await managed.session.emptyTrash()
            return .successJSON(.object(["target": .string(managed.target), "status": .string(code.description)]))

        case "restart":
            let code = try await managed.session.restart(force: params["force"]?.boolValue ?? false)
            return .successJSON(.object(["target": .string(managed.target), "status": .string(code.description)]))

        case "shutdown":
            let code = try await managed.session.shutDown(force: params["force"]?.boolValue ?? false)
            return .successJSON(.object(["target": .string(managed.target), "status": .string(code.description)]))

        case "sleep":
            let code = try await managed.session.sleep()
            return .successJSON(.object(["target": .string(managed.target), "status": .string(code.description)]))

        default:
            throw WASIMCPError.invalidArgument("Unsupported ana_command action '\(action)'.")
        }
    }

    private func handleANAScreenshot(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let target = args["target"]?.stringValue
        let anaSessionID = args["ana_session_id"]?.stringValue
        let controlMode = args["control_mode"]?.boolValue ?? false
        let keepSession = (args["keep_session"]?.boolValue ?? false) || controlMode || (anaSessionID != nil)
        let refresh = args["refresh"]?.boolValue ?? false
        let useTileProtocol = args["use_tile_protocol"]?.boolValue
        let timeoutSec = min(15.0, max(1.0, args["timeout_seconds"]?.doubleValue ?? 5.0))
        let maxWidth = args["max_width"]?.intValue
        let maxHeight = args["max_height"]?.intValue

        // If the GUI already has an active Remote Screen window observing this exact machine
        // and caller only wants a read-only snapshot, return its live composited framebuffer directly.
        if !controlMode && anaSessionID == nil,
           let target,
           let openWin = boundAppState?.anaService.remoteWindows.first(where: {
               $0.isOpen && ($0.computerName.caseInsensitiveCompare(target) == .orderedSame || $0.addressString == target)
           }),
           let fb = openWin.framebuffer,
           let png = fb.toPNG()
        {
            let payload: WASIJSONValue = .object([
                "target": .string(openWin.computerName),
                "source": "gui_remote_window",
                "width": .int(fb.width),
                "height": .int(fb.height),
                "output_width": .int(fb.width),
                "output_height": .int(fb.height),
                "bit_depth": .int(Int(fb.bitDepth)),
                "is_screen_locked": .bool(fb.isScreenLocked),
                "png_bytes": .int(png.count),
            ])
            return .successJSON(payload, extraContent: [.imagePNG(png)])
        }

        let (managed, isTemp) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            credentials: args["credentials"]?.objectValue,
            timeoutSeconds: timeoutSec,
            keepSession: keepSession
        )

        do {
            let capture = try await managed.session.captureScreenshot(
                controlMode: controlMode ? .controlShared : .observe,
                useTileProtocol: useTileProtocol,
                timeout: .milliseconds(Int((timeoutSec * 1000.0).rounded())),
                maxWidth: maxWidth,
                maxHeight: maxHeight,
                keepObserving: keepSession,
                requestRefresh: refresh
            )
            if isTemp {
                await managed.session.disconnect()
            }
            let payload: WASIJSONValue = .object([
                "target": .string(managed.target),
                "ana_session_id": keepSession ? .string(managed.id) : .null,
                "control_mode": .bool(controlMode),
                "width": .int(capture.width),
                "height": .int(capture.height),
                "output_width": .int(capture.outputWidth),
                "output_height": .int(capture.outputHeight),
                "bit_depth": .int(Int(capture.bitDepth)),
                "frames_applied": .int(capture.framesApplied),
                "tiles_updated": .int(capture.tilesUpdated),
                "is_screen_locked": .bool(capture.isScreenLocked),
                "png_bytes": .int(capture.pngData.count),
            ])
            return .successJSON(payload, extraContent: [.imagePNG(capture.pngData)])
        } catch {
            if isTemp {
                await managed.session.disconnect()
            }
            throw error
        }
    }

    private func handleANAInput(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let action = (try reqString(args, "action")).lowercased()
        let target = args["target"]?.stringValue
        let anaSessionID = args["ana_session_id"]?.stringValue
        let keepSession = args["keep_session"]?.boolValue ?? true
        let captureScreenshot = args["capture_screenshot"]?.boolValue ?? false
        let settleMs = max(0, min(5000, args["settle_ms"]?.intValue ?? 250))
        let timeoutSec = min(15.0, max(1.0, args["timeout_seconds"]?.doubleValue ?? 5.0))
        let mods = try ANAAdbKeyMapper.parseModifiers(args["modifiers"]?.arrayValue?.compactMap(\.stringValue) ?? [])

        let (managed, isTemp) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            credentials: args["credentials"]?.objectValue,
            timeoutSeconds: timeoutSec,
            keepSession: keepSession
        )

        do {
            let observing = await managed.session.isObserving
            let currentMode = await managed.session.screenControlMode
            if !observing || currentMode == .observe {
                _ = try await managed.session.startObserving(controlMode: .controlShared)
            }

            switch action {
            case "move":
                let x = UInt16(clamping: try reqInt(args, "x"))
                let y = UInt16(clamping: try reqInt(args, "y"))
                try await managed.session.sendMove(x: x, y: y, modifiers: mods)
            case "click":
                let x = UInt16(clamping: try reqInt(args, "x"))
                let y = UInt16(clamping: try reqInt(args, "y"))
                try await managed.session.sendClick(x: x, y: y, modifiers: mods)
            case "double_click":
                let x = UInt16(clamping: try reqInt(args, "x"))
                let y = UInt16(clamping: try reqInt(args, "y"))
                try await managed.session.sendDoubleClick(x: x, y: y, modifiers: mods)
            case "drag":
                let x = UInt16(clamping: try reqInt(args, "x"))
                let y = UInt16(clamping: try reqInt(args, "y"))
                let toX = UInt16(clamping: try reqInt(args, "to_x"))
                let toY = UInt16(clamping: try reqInt(args, "to_y"))
                let steps = args["steps"]?.intValue ?? 8
                try await managed.session.sendDrag(fromX: x, fromY: y, toX: toX, toY: toY, steps: steps, modifiers: mods)
            case "key":
                let key = try reqString(args, "key")
                _ = try await managed.session.sendKeyCombo(key: key, modifiers: mods)
            case "type":
                let text = try reqString(args, "text")
                _ = try await managed.session.typeText(text)
            default:
                throw WASIMCPError.invalidArgument("Unsupported ana_input action '\(action)'.")
            }

            var extra: [WASIMCPContentBlock] = []
            var payloadObj: [String: WASIJSONValue] = [
                "target": .string(managed.target),
                "ana_session_id": keepSession ? .string(managed.id) : .null,
                "action": .string(action),
                "ok": true,
            ]

            if captureScreenshot {
                if settleMs > 0 {
                    try? await Task.sleep(for: .milliseconds(settleMs))
                }
                let capture = try await managed.session.captureScreenshot(
                    controlMode: .controlShared,
                    timeout: .milliseconds(Int((timeoutSec * 1000.0).rounded())),
                    maxWidth: args["max_width"]?.intValue,
                    maxHeight: args["max_height"]?.intValue,
                    keepObserving: keepSession,
                    requestRefresh: true
                )
                payloadObj["width"] = .int(capture.width)
                payloadObj["height"] = .int(capture.height)
                payloadObj["png_bytes"] = .int(capture.pngData.count)
                extra.append(.imagePNG(capture.pngData))
            }

            if isTemp {
                await managed.session.disconnect()
            }
            return .successJSON(.object(payloadObj), extraContent: extra)
        } catch {
            if isTemp {
                await managed.session.disconnect()
            }
            throw error
        }
    }

    // MARK: - AppleScript Tool (`applescript_run`)

    private func handleAppleScriptRun(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let source = try reqString(args, "script")
        let checkOnly = args["check_only"]?.boolValue ?? false

        if checkOnly {
            let program = try AppleScriptParser.parse(source)
            return .successJSON(.object([
                "valid": true,
                "statement_count": .int(program.statements.count),
            ]))
        }

        let execResult = try await AppleScriptInterpreter.run(source)
        return .successJSON(.object([
            "result": .string(execResult.value.appleScriptDescription),
            "logs": .array(execResult.logs.map(WASIJSONValue.string)),
        ]))
    }

    // MARK: - Platinum GUI Tools (`gui_state`, `gui_action`)

    private func handleGUIState() -> WASIMCPCallResult {
        guard let appState = boundAppState else {
            return .successJSON(.object(["ready": false]))
        }
        let mcp = appState.mcpService
        let sessionsJSON: [WASIJSONValue] = appState.browserSessions.filter(\.isOpen).map { s in
            .object([
                "window_id": .string(s.id.uuidString),
                "server_name": .string(s.serverName),
                "volume": .string(s.volumeName),
                "path": .string("/" + s.pathComponents.joined(separator: "/")),
                "item_count": .int(s.items.count),
                "selected_names": .array(s.selectedItems.map { .string($0.name) }),
                "quick_look_open": .bool(s.quickLook.isOpen),
                "quick_look_item": s.quickLook.isOpen ? .string(s.quickLook.fileName) : .null,
            ])
        }
        let discoveredJSON: [WASIJSONValue] = appState.discoveredServers.map { s in
            .object([
                "object": .string(s.object),
                "type": .string(s.type),
                "zone": .string(s.zone),
                "address": .string("\(s.network).\(s.node).\(s.socket)"),
            ])
        }
        return .successJSON(.object([
            "ready": true,
            "runtime": "wasm32-unknown-wasip1",
            "node_address": WASIVirtualEnvironment.node.address.map { .string("\($0.network).\($0.node)") } ?? .null,
            "hosted_server": .string(WASIVirtualEnvironment.shared.hostedServerName),
            "windows": .object([
                "chooser": .bool(appState.showMainWindow),
                "main_window_view": .string(appState.mainWindowViewMode.rawValue),
                "network_map": .bool(appState.showMainWindow && !appState.isMainWindowCompact && appState.mainWindowViewMode == .map),
                "network_map_orientation": .string(appState.networkMapState.orientation.rawValue),
                "network_map_inspector": .bool(appState.networkMapState.isInspectorOpen),
                "settings": .bool(appState.showSettings),
                "mcp_activity": .bool(appState.showMCPActivity),
                "appletalk_tools": .bool(appState.showAppleTalkTools),
                "script_editor": .bool(appState.showScriptEditor),
            ]),
            "webmcp": .object([
                "listening": .bool(mcp.isListening),
                "browser_supported": .bool(mcp.webMCPBrowserSupported),
                "api_variant": .string(mcp.webMCPAPIVariant),
                "registered_tools": .int(mcp.registeredToolCount),
                "read_only": .bool(mcp.readOnly),
                "status_message": .string(mcp.statusMessage),
                "activity_count": .int(mcp.recentActivity.count),
            ]),
            "discovered_servers": .array(discoveredJSON),
            "finder_windows": .array(sessionsJSON),
            "active_afp_sessions": .array(afpSessions.keys.sorted().map(WASIJSONValue.string)),
            "active_ana_sessions": .array(anaSessions.keys.sorted().map(WASIJSONValue.string)),
        ]))
    }

    private func handleGUIAction(args: [String: WASIJSONValue]) throws -> WASIMCPCallResult {
        guard let appState = boundAppState else {
            throw WASIMCPError.notFound("AfterTalk GUI is not initialized.")
        }
        let action = (try reqString(args, "action")).lowercased()
        switch action {
        case "open_window":
            let win = (try reqString(args, "window")).lowercased()
            switch win {
            case "main": appState.openMainWindow()
            case "network_map", "map": appState.openNetworkMapWindow()
            case "chooser": appState.openChooserWindow()
            case "mcp_activity": appState.openMCPActivityWindow()
            case "settings": appState.openSettingsWindow()
            case "mcp_settings": appState.openMCPSettingsWindow()
            case "appletalk_tools": appState.openAppleTalkToolsWindow()
            case "script_editor": appState.openScriptEditorWindow()
            case "laserwriter_utility", "printer_utility": appState.openLaserWriterUtilityWindow()
            case "about": appState.openAboutDialog()
            default:
                throw WASIMCPError.invalidArgument("Unknown window '\(win)'.")
            }
            return .successJSON(.object(["action": "open_window", "window": .string(win), "ok": true]))

        case "close_window":
            let win = (try reqString(args, "window")).lowercased()
            switch win {
            case "chooser", "main": appState.showMainWindow = false
            case "mcp_activity": appState.showMCPActivity = false
            case "settings": appState.showSettings = false
            case "appletalk_tools": appState.showAppleTalkTools = false
            case "script_editor": appState.showScriptEditor = false
            case "laserwriter_utility", "printer_utility":
                appState.showLaserWriterUtility = false
                appState.laserWriterUtility.stop()
            case "about": appState.showAbout = false
            default:
                throw WASIMCPError.invalidArgument("Unknown window '\(win)'.")
            }
            return .successJSON(.object(["action": "close_window", "window": .string(win), "ok": true]))

        case "set_main_view":
            let mode = (try reqString(args, "view")).lowercased()
            switch mode {
            case "map": appState.openNetworkMapWindow()
            case "chooser": appState.openChooserWindow()
            default:
                throw WASIMCPError.invalidArgument("Expected view 'map' or 'chooser'.")
            }
            return .successJSON(.object(["action": "set_main_view", "view": .string(mode), "ok": true]))

        case "set_map_orientation":
            let raw = (try reqString(args, "orientation")).lowercased()
            let orientation: NetworkMapOrientation
            switch raw {
            case "topdown", "top_down", "top-down", "td": orientation = .topDown
            case "lefttoright", "left_to_right", "left-to-right", "lr": orientation = .leftToRight
            default:
                throw WASIMCPError.invalidArgument("Expected orientation 'topDown' or 'leftToRight'.")
            }
            appState.setNetworkMapOrientation(orientation)
            return .successJSON(.object(["action": "set_map_orientation", "orientation": .string(orientation.rawValue), "ok": true]))

        case "select_map_node":
            let query = args["node"]?.stringValue ?? args["id"]?.stringValue ?? ""
            let snap = appState.buildNetworkMapSnapshot()
            if query.isEmpty {
                appState.networkMapState.selectedNodeID = nil
                return .successJSON(.object(["action": "select_map_node", "node_id": .null, "ok": true]))
            }
            guard let matched = snap.nodes.first(where: { $0.id == query || $0.title.caseInsensitiveCompare(query) == .orderedSame }) else {
                throw WASIMCPError.notFound("Network Map node '\(query)' not found.")
            }
            appState.networkMapState.selectedNodeID = matched.id
            return .successJSON(.object(["action": "select_map_node", "node_id": .string(matched.id), "ok": true]))

        case "open_map_inspector":
            let query = args["node"]?.stringValue ?? args["id"]?.stringValue ?? appState.networkMapState.selectedNodeID ?? ""
            let snap = appState.buildNetworkMapSnapshot()
            guard let matched = snap.nodes.first(where: { $0.id == query || $0.title.caseInsensitiveCompare(query) == .orderedSame }) else {
                throw WASIMCPError.notFound("Network Map node '\(query)' not found.")
            }
            appState.openNetworkMapInspector(for: matched)
            return .successJSON(.object(["action": "open_map_inspector", "node_id": .string(matched.id), "ok": true]))

        case "close_map_inspector":
            appState.closeNetworkMapInspector()
            return .successJSON(.object(["action": "close_map_inspector", "ok": true]))

        case "open_map_context_menu":
            let query = args["node"]?.stringValue ?? args["id"]?.stringValue ?? appState.networkMapState.selectedNodeID ?? ""
            let snap = appState.buildNetworkMapSnapshot()
            guard let matched = snap.nodes.first(where: { $0.id == query || $0.title.caseInsensitiveCompare(query) == .orderedSame }) else {
                throw WASIMCPError.notFound("Network Map node '\(query)' not found.")
            }
            appState.networkMapState.selectedNodeID = matched.id
            appState.networkMapState.contextMenuNodeID = matched.id
            appState.networkMapState.pendingOpenContextMenu = true
            return .successJSON(.object(["action": "open_map_context_menu", "node_id": .string(matched.id), "ok": true]))

        case "refresh_nbp":
            WASIVirtualEnvironment.shared.triggerNBPRefresh()
            return .successJSON(.object(["action": "refresh_nbp", "ok": true]))

        case "quick_look", "browser.quick_look":
            if let diskSession = appState.focusedDiskImageSession
                ?? (appState.activeBrowserSession == nil ? appState.diskImageSessions.first(where: \.isOpen) : nil) {
                if args["close"]?.boolValue == true {
                    diskSession.closeContentViewer()
                    return .successJSON(.object(["action": "quick_look", "quick_look_open": false, "ok": true]))
                }
                if let step = args["step"]?.intValue, step != 0 {
                    diskSession.stepQuickLookSelection(delta: step)
                } else if let name = (args["item"] ?? args["name"])?.stringValue,
                          let target = diskSession.quickLookOrderedItems.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    diskSession.selectedNodeIDs = [target.nodeID]
                    diskSession.openQuickLook(for: target)
                } else {
                    diskSession.toggleQuickLook()
                }
                return .successJSON(.object([
                    "action": "quick_look",
                    "quick_look_open": .bool(diskSession.quickLook.isOpen),
                    "quick_look_item": diskSession.quickLook.isOpen ? .string(diskSession.quickLook.fileName) : .null,
                    "ok": true,
                ]))
            }
            guard let session = appState.activeBrowserSession else {
                throw WASIMCPError.invalidArgument("No open Finder or Disk Image browser window for quick_look.")
            }
            if args["close"]?.boolValue == true {
                session.closeContentViewer()
                return .successJSON(.object(["action": "quick_look", "quick_look_open": false, "ok": true]))
            }
            if let step = args["step"]?.intValue, step != 0 {
                session.stepQuickLookSelection(delta: step)
            } else if let name = (args["item"] ?? args["name"])?.stringValue,
                      let target = session.quickLookOrderedItems.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                session.selectedNodeIDs = [target.nodeID]
                session.openQuickLook(for: target)
            } else {
                session.toggleQuickLook()
            }
            return .successJSON(.object([
                "action": "quick_look",
                "quick_look_open": .bool(session.quickLook.isOpen),
                "quick_look_item": session.quickLook.isOpen ? .string(session.quickLook.fileName) : .null,
                "ok": true,
            ]))

        case "set_appearance":
            let mode = (try reqString(args, "mode")).lowercased()
            switch mode {
            case "light": appState.selectAppearanceMode(.light)
            case "dark": appState.selectAppearanceMode(.dark)
            case "system": appState.selectAppearanceMode(.system)
            default:
                throw WASIMCPError.invalidArgument("Expected appearance mode 'light', 'dark', or 'system'.")
            }
            return .successJSON(.object(["action": "set_appearance", "mode": .string(mode), "ok": true]))

        default:
            throw WASIMCPError.invalidArgument("Unsupported gui_action '\(action)'. Expected open_window, close_window, quick_look, refresh_nbp, or set_appearance.")
        }
    }

    // MARK: - Resolution & Session Helpers

    private func resolveAppleTalkTarget(
        _ raw: String,
        defaultType: String
    ) async throws -> (name: String, type: String, zone: String, address: AppleTalkAddress) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WASIMCPError.invalidArgument("Target cannot be empty.")
        }

        // 1. Numeric AppleTalk address (`net.node` or `net.node.socket`)
        let dotParts = trimmed.split(separator: ".")
        if (dotParts.count == 2 || dotParts.count == 3),
           let net = UInt16(dotParts[0]),
           let node = UInt8(dotParts[1])
        {
            let defaultSock: UInt8 = defaultType == ANAConstants.primaryNBPType ? ANAConstants.ddpSocket : 250
            let sock = dotParts.count == 3 ? (UInt8(dotParts[2]) ?? defaultSock) : defaultSock
            return (trimmed, defaultType, "*", AppleTalkAddress(network: net, node: node, socket: sock))
        }

        // 2. Parse optional `object:type@zone` NBP syntax
        var objQuery = trimmed
        var typeQuery = defaultType
        var zoneQuery = "*"
        if let atIdx = objQuery.firstIndex(of: "@") {
            zoneQuery = String(objQuery[objQuery.index(after: atIdx)...])
            objQuery = String(objQuery[..<atIdx])
        }
        if let colonIdx = objQuery.firstIndex(of: ":") {
            typeQuery = String(objQuery[objQuery.index(after: colonIdx)...])
            objQuery = String(objQuery[..<colonIdx])
        }

        // 2b. Fast self-resolution for AfterTalk's own hosted AFP server (`AfterTalk` / `localhost`)
        let hosted = WASIVirtualEnvironment.shared.hostedServerName
        if (AppleTalkNameCodec.equalsCaseInsensitive(objQuery, hosted)
            || objQuery.caseInsensitiveCompare("localhost") == .orderedSame),
           (typeQuery == "=" || typeQuery.caseInsensitiveCompare("AFPServer") == .orderedSame),
           let localAddr = WASIVirtualEnvironment.node.address
        {
            let sock = WASIVirtualEnvironment.shared.activeServerSocketNumber
            return (
                hosted,
                "AFPServer",
                "*",
                AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: sock)
            )
        }

        // 3. Check cached NBP entries first (instant resolution for already-discovered Macs)
        if let entries = boundAppState?.nbpBrowser.allEntries {
            if let hit = entries.first(where: {
                AppleTalkNameCodec.equalsCaseInsensitive($0.object, objQuery)
                    && (typeQuery == "=" || AppleTalkNameCodec.equalsCaseInsensitive($0.type, typeQuery))
            }) {
                return (
                    hit.object,
                    hit.type,
                    hit.zone,
                    AppleTalkAddress(network: hit.network, node: hit.node, socket: hit.socket)
                )
            }
        }

        // 4. Live EtherTalk Phase 2 NBP lookup on WASIVirtualEnvironment.node
        let node = WASIVirtualEnvironment.node
        _ = try await node.start()
        let tuples = try await node.lookup(
            object: objQuery,
            type: typeQuery,
            zone: zoneQuery,
            timeout: .milliseconds(1800),
            interval: .milliseconds(400),
            limit: 16
        )
        if let first = tuples.first {
            return (
                first.object,
                first.type,
                first.zone,
                AppleTalkAddress(network: first.network, node: first.node, socket: first.socket)
            )
        }

        throw WASIMCPError.notFound("Could not resolve AppleTalk target '\(raw)' via NBP (\(objQuery):\(typeQuery)@\(zoneQuery)).")
    }

    private func resolveAFPSessionAndPath(
        args: [String: WASIJSONValue]
    ) async throws -> (managed: ManagedAFPSession, volume: String, path: String, ephemeral: Bool) {
        let targetObj = args["target"]?.objectValue
        let sid = targetObj?["session_id"]?.stringValue ?? args["session_id"]?.stringValue
        let requestedVolume = targetObj?["volume"]?.stringValue ?? args["volume"]?.stringValue
        let path = targetObj?["path"]?.stringValue ?? args["path"]?.stringValue ?? "/"

        if let sid, !sid.isEmpty {
            guard let managed = afpSessions[sid] else {
                throw WASIMCPError.sessionNotFound(sid)
            }
            let volName: String
            if let v = requestedVolume, !v.isEmpty {
                try await ensureVolumeOpen(v, sessionID: sid)
                volName = v
            } else if let existing = managed.openedVolumes.first {
                volName = existing
            } else {
                let vols = try await managed.session.listVolumes()
                guard let first = vols.first else {
                    throw WASIMCPError.notFound("No AFP volumes available on '\(managed.serverName)'.")
                }
                try await ensureVolumeOpen(first.name, sessionID: sid)
                volName = first.name
            }
            guard let fresh = afpSessions[sid] else {
                throw WASIMCPError.sessionNotFound(sid)
            }
            return (fresh, volName, path, false)
        }

        // Convenience shorthand: allow `server` + optional `volume` + optional `credentials` without manual `afp_connect`.
        if let serverName = args["server"]?.stringValue ?? args["saved_server"]?.stringValue, !serverName.isEmpty {
            let resolved = try await resolveAppleTalkTarget(serverName, defaultType: "AFPServer")
            let creds = args["credentials"]?.objectValue
            let username = creds?["username"]?.stringValue
            let password = creds?["password"]?.stringValue
            let explicitMode = creds?["mode"]?.stringValue?.lowercased()
            let useRegisteredLogin = (explicitMode != "guest") && (username?.isEmpty == false)
            let transport = WASIVirtualEnvironment.shared.makeAFPTransport(to: resolved.address)
            let config = AFPSessionConfig(
                transport: .etherTalk(interface: "wasm0"),
                username: useRegisteredLogin ? username : nil,
                password: useRegisteredLogin ? password : nil,
                initialVolume: requestedVolume,
                readOnly: true
            )
            let session = AFPSession(config: config, transport: transport)
            do {
                try await session.connect()
                if useRegisteredLogin, let u = username, !u.isEmpty {
                    try await session.login(
                        username: u, password: password ?? "",
                        allowCleartext: creds?["allow_cleartext_password"]?.boolValue ?? false
                    )
                } else {
                    try await session.loginGuest()
                }
                let vols = try await session.listVolumes()
                let volName = requestedVolume ?? vols.first?.name ?? ""
                guard !volName.isEmpty else {
                    throw WASIMCPError.notFound("No AFP volumes available on '\(resolved.name)'.")
                }
                try await session.openVolume(volName)
                let managed = ManagedAFPSession(
                    id: "ephemeral",
                    serverName: resolved.name,
                    address: resolved.address,
                    session: session,
                    readOnly: true,
                    openedVolumes: [volName]
                )
                return (managed, volName, path, true)
            } catch {
                await session.disconnect()
                throw error
            }
        }

        throw WASIMCPError.invalidArgument("Provide 'session_id' (from afp_connect), 'target', or 'server'.")
    }

    private func ensureVolumeOpen(_ volumeName: String, sessionID: String) async throws {
        guard let managed = afpSessions[sessionID] else {
            throw WASIMCPError.sessionNotFound(sessionID)
        }
        if !managed.openedVolumes.contains(where: { $0.caseInsensitiveCompare(volumeName) == .orderedSame }) {
            try await managed.session.openVolume(volumeName)
            guard var fresh = afpSessions[sessionID] else {
                throw WASIMCPError.sessionNotFound(sessionID)
            }
            if !fresh.openedVolumes.contains(where: { $0.caseInsensitiveCompare(volumeName) == .orderedSame }) {
                fresh.openedVolumes.append(volumeName)
                afpSessions[sessionID] = fresh
            }
        }
    }

    private func acquireANASession(
        target: String?,
        anaSessionID: String?,
        credentials: [String: WASIJSONValue]?,
        timeoutSeconds: Double,
        keepSession: Bool
    ) async throws -> (managed: ManagedANASession, isTemporary: Bool) {
        if let id = anaSessionID, !id.isEmpty {
            guard let existing = anaSessions[id] else {
                throw WASIMCPError.sessionNotFound(id)
            }
            return (existing, false)
        }

        guard let target, !target.isEmpty else {
            throw WASIMCPError.invalidArgument("Provide 'target' (NBP 'MLS 2.0' name or AppleTalk address) or 'ana_session_id'.")
        }

        let resolved = try await resolveAppleTalkTarget(target, defaultType: ANAConstants.primaryNBPType)
        let endpoint = ANAClientEndpoint(
            name: resolved.name,
            nbpType: resolved.type,
            zone: resolved.zone,
            address: resolved.address,
            interface: "wasm0"
        )
        let username = credentials?["username"]?.stringValue ?? ""
        let password = credentials?["password"]?.stringValue ?? ANAConstants.defaultClassicPassword
        let session = try await ANAClient.connect(
            to: endpoint,
            using: WASIVirtualEnvironment.node,
            username: username,
            password: password,
            adminName: "AfterTalk WebMCP",
            requestTimeout: .milliseconds(Int((timeoutSeconds * 1000.0).rounded()))
        )

        if keepSession {
            let sid = "ana-\(nextANASessionNum)"
            nextANASessionNum += 1
            let managed = ManagedANASession(id: sid, target: resolved.name, endpoint: endpoint, session: session)
            anaSessions[sid] = managed
            return (managed, false)
        } else {
            let managed = ManagedANASession(id: "ana-tmp", target: resolved.name, endpoint: endpoint, session: session)
            return (managed, true)
        }
    }

    // MARK: - Formatting & Validation Helpers

    private func reqString(_ args: [String: WASIJSONValue], _ key: String) throws -> String {
        guard let str = args[key]?.stringValue, !str.isEmpty else {
            throw WASIMCPError.invalidArgument("Missing required string parameter '\(key)'.")
        }
        return str
    }

    private func reqInt(_ args: [String: WASIJSONValue], _ key: String) throws -> Int {
        guard let val = args[key]?.intValue else {
            throw WASIMCPError.invalidArgument("Missing required integer parameter '\(key)'.")
        }
        return val
    }

    private static func normalizeAFPPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" || trimmed == ":" {
            return ""
        }
        if !trimmed.contains("/") && trimmed.contains(":") {
            let converted = trimmed.split(separator: ":").map(String.init).joined(separator: "/")
            return "/" + converted
        }
        return trimmed.hasPrefix("/") ? trimmed : ("/" + trimmed)
    }

    /// Strips any leading slash so AFP `FPGetFileDirParms` / `FPOpenFork` / `FPEnumerate`
    /// receive a genuine volume-relative AFP path (Inside AppleTalk Ch. 13: a leading
    /// separator byte on a non-empty path is a literal character or parent-dir escape,
    /// not a POSIX root prefix).
    private static func afpRelativePath(_ slashPath: String) -> String {
        String(slashPath.drop(while: { $0 == "/" }))
    }

    private static func encodeAFPFileInfo(_ item: AFPFileInfo) -> WASIJSONValue {
        .object([
            "name": .string(item.name),
            "node_id": .int(Int(item.nodeID)),
            "parent_directory_id": .int(Int(item.parentDirectoryID)),
            "is_directory": .bool(item.isDirectory),
            "data_fork_length": .int(Int(clamping: item.dataForkLength)),
            "resource_fork_length": .int(Int(clamping: item.resourceForkLength)),
            "file_type": item.finderInfo.map { .string($0.fileType.stringValue) } ?? .null,
            "creator": item.finderInfo.map { .string($0.creator.stringValue) } ?? .null,
            "is_invisible": .bool(item.finderInfo?.finderFlags.contains(.isInvisible) ?? false),
            "modified_timestamp": item.modificationDate.map { .double($0.timeIntervalSince1970) } ?? .null,
        ])
    }

    private static func looksLikeText(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        var controlCount = 0
        for b in data.prefix(512) {
            if b == 0 { return false }
            if b < 0x20 && b != 0x09 && b != 0x0A && b != 0x0D {
                controlCount += 1
            }
        }
        return controlCount * 10 < min(data.count, 512)
    }

    private static func decodeHexOrBase64(_ input: String) throws -> Data {
        let compact = input.filter { !$0.isWhitespace }
        guard !compact.isEmpty else {
            throw WASIMCPError.invalidArgument("Packet data cannot be empty.")
        }
        let isHex = compact.count % 2 == 0 && compact.allSatisfy { $0.isHexDigit }
        if isHex {
            var out = Data(capacity: compact.count / 2)
            var idx = compact.startIndex
            while idx < compact.endIndex {
                let next = compact.index(idx, offsetBy: 2)
                if let byte = UInt8(compact[idx..<next], radix: 16) {
                    out.append(byte)
                }
                idx = next
            }
            return out
        }
        if let decoded = Data(base64Encoded: compact) {
            return decoded
        }
        throw WASIMCPError.invalidArgument("Input 'data' must be valid hex or base64 bytes.")
    }

    private static func isMutatingCall(tool: String, args: [String: WASIJSONValue]) -> Bool {
        switch tool {
        case "afp_write_file", "afp_manage_entry", "ana_input":
            return true
        case "ana_command":
            let action = args["action"]?.stringValue?.lowercased() ?? ""
            return !["status", "privileges", "inventory", "ping", "disconnect"].contains(action)
        case "applescript_run":
            return !(args["check_only"]?.boolValue ?? false)
        default:
            return false
        }
    }

    private static func summarizeArgs(_ args: [String: WASIJSONValue]) -> String {
        guard !args.isEmpty else { return "" }
        let safeKeys = args.keys.sorted().filter { !$0.lowercased().contains("password") }
        let parts = safeKeys.prefix(4).compactMap { key -> String? in
            guard let v = args[key] else { return nil }
            switch v {
            case .string(let s):
                let clipped = s.count > 40 ? String(s.prefix(37)) + "..." : s
                return "\(key)=\(clipped)"
            case .int(let i): return "\(key)=\(i)"
            case .double(let d): return "\(key)=\(d)"
            case .bool(let b): return "\(key)=\(b)"
            default: return nil
            }
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Tool Schema Definitions

    private static func objSchema(
        properties: [String: WASIJSONValue],
        required: [String] = []
    ) -> WASIJSONValue {
        var dict: [String: WASIJSONValue] = [
            "type": "object",
            "properties": .object(properties),
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map(WASIJSONValue.string))
        }
        return .object(dict)
    }

    private static let readOnlyHints = WASIMCPToolAnnotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: true
    )

    private static let mutatingHints = WASIMCPToolAnnotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: true
    )

    private static let nonDestructiveHints = WASIMCPToolAnnotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: true
    )

    private static let catalog: [WASIMCPToolDescriptor] = [
        WASIMCPToolDescriptor(
            name: "talk_list_interfaces",
            description: "List AfterTalk's live browser virtual EtherTalk Phase 2 interface (wasm0), MAC address, acquired AppleTalk node address, and Ethernet frame counters.",
            inputSchema: objSchema(properties: [:]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "talk_discover",
            description: "Discover live Classic Mac emulators and services on the browser virtual EtherTalk Phase 2 AppleTalk LAN via NBP (AFPServer, MLS 2.0, LaserWriter, Workstation, or '=' for all).",
            inputSchema: objSchema(properties: [
                "nbp_object": ["type": "string", "description": "NBP object filter (default '=')."],
                "nbp_type": ["type": "string", "description": "NBP type filter ('AFPServer', 'MLS 2.0', 'LaserWriter', or '=' for all)."],
                "zone": ["type": "string", "description": "AppleTalk zone filter (default '*')."],
                "group_by_machine": ["type": "boolean", "description": "Group NBP entities by AppleTalk machine node (default true)."],
                "timeout_seconds": ["type": "number", "description": "Discovery window in seconds (default 1.5)."],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "talk_probe",
            description: "Probe a live Classic Mac on the virtual AppleTalk LAN: resolves NBP address, runs AEP Echo ping (RTT/loss), and queries unauthenticated AFP FPGetSrvrInfo.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "NBP name (e.g. 'Quadra 650', 'AfterTalk') or AppleTalk net.node[.socket]."],
                    "checks": ["type": "array", "items": ["type": "string"], "description": "Subset of ['resolve', 'ping', 'afp'] (default all)."],
                    "ping_count": ["type": "integer", "description": "AEP echo packet count (default 3, max 10)."],
                    "payload_size": ["type": "integer", "description": "AEP echo payload bytes (default 32)."],
                ],
                required: ["target"]
            ),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "talk_decode_packet",
            description: "Dissect raw hex or base64 EtherTalk Phase 2 / 802.3 SNAP frame or DDP datagram bytes using AfterTalk's pure-Swift AppleTalkPacketDecoder.",
            inputSchema: objSchema(
                properties: [
                    "data": ["type": "string", "description": "Hex or base64 encoded raw bytes."],
                    "layer": ["type": "string", "enum": ["ethernet_frame", "ddp_datagram"], "description": "Input framing layer (default 'ethernet_frame')."],
                ],
                required: ["data"]
            ),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_connect",
            description: "Connect and authenticate a live AFP 2.2 session over EtherTalk Phase 2 (ASP/ATP/DDP) to a Classic Mac on the browser LAN (e.g. 'Quadra 650' or 'AfterTalk'), list volumes, and optionally open a volume or Platinum Finder window.",
            inputSchema: objSchema(properties: [
                "server": ["type": "string", "description": "NBP server name (e.g. 'Quadra 650', 'Quadra 650:AFPServer@*', 'AfterTalk') or AppleTalk net.node[.socket]."],
                "saved_server": ["type": "string", "description": "Alias for 'server'."],
                "volume": ["type": "string", "description": "Optional volume name to open immediately (e.g. 'Macintosh HD')."],
                "read_only": ["type": "boolean", "description": "Open session in read-only mode."],
                "open_in_gui": ["type": "boolean", "description": "Also open a live Platinum Finder window inside AfterTalk for this volume."],
                "credentials": [
                    "type": "object",
                    "description": "Optional credentials: { mode: 'guest'|'password', username?, password? }.",
                ],
            ]),
            annotations: nonDestructiveHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_disconnect",
            description: "Cleanly close volumes and disconnect an active AFP session.",
            inputSchema: objSchema(
                properties: ["session_id": ["type": "string", "description": "AFP session ID returned by afp_connect."]],
                required: ["session_id"]
            ),
            annotations: nonDestructiveHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_volumes",
            description: "List, open, close, or query capacity statistics for volumes on an active AFP session.",
            inputSchema: objSchema(
                properties: [
                    "session_id": ["type": "string"],
                    "action": ["type": "string", "enum": ["list", "open", "close", "stats"]],
                    "volume": ["type": "string"],
                ],
                required: ["session_id", "action"]
            ),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_ls",
            description: "List files and folders on a live Classic Mac AFP volume (using an active session_id from afp_connect, a FileTarget, or a direct server + volume shorthand such as server='Quadra 650', volume='Macintosh HD').",
            inputSchema: objSchema(properties: [
                "session_id": ["type": "string", "description": "Active AFP session ID from afp_connect."],
                "server": ["type": "string", "description": "Optional shorthand: NBP server name (e.g. 'Quadra 650') to connect as Guest automatically."],
                "volume": ["type": "string", "description": "Volume name (e.g. 'Macintosh HD')."],
                "path": ["type": "string", "description": "Folder path using '/' or HFS ':' separators (default '/')."],
                "include_hidden": ["type": "boolean", "description": "Include Classic Mac system/invisible folders (default false)."],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_stat",
            description: "Inspect Classic Mac file or folder metadata (data/resource fork sizes, 4CC Type/Creator, FinderInfo visibility, node ID, modified date) over AFP.",
            inputSchema: objSchema(properties: [
                "session_id": ["type": "string"],
                "server": ["type": "string"],
                "volume": ["type": "string"],
                "path": ["type": "string"],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_read_file",
            description: "Read a Classic Mac file's data or resource fork over AFP with automatic MacRoman + CR conversion for TEXT files.",
            inputSchema: objSchema(properties: [
                "session_id": ["type": "string"],
                "server": ["type": "string"],
                "volume": ["type": "string"],
                "path": ["type": "string"],
                "fork": ["type": "string", "enum": ["data", "resource"], "description": "Fork to read (default 'data')."],
                "encoding": ["type": "string", "enum": ["auto", "macroman", "utf8", "base64"], "description": "Output encoding (default 'auto')."],
                "offset": ["type": "integer"],
                "length": ["type": "integer"],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_write_file",
            description: "Create or overwrite a file's data fork on an active writable AFP session (auto-converting UTF-8/LF to MacRoman/CR by default).",
            inputSchema: objSchema(
                properties: [
                    "session_id": ["type": "string"],
                    "volume": ["type": "string"],
                    "path": ["type": "string"],
                    "content": ["type": "string"],
                    "encoding": ["type": "string", "enum": ["macroman", "utf8", "base64"]],
                    "file_type": ["type": "string", "description": "Optional 4-character HFS file type (e.g. 'TEXT')."],
                    "creator": ["type": "string", "description": "Optional 4-character HFS creator (e.g. 'ttxt')."],
                    "overwrite": ["type": "boolean"],
                    "create_parents": ["type": "boolean"],
                ],
                required: ["session_id", "path", "content"]
            ),
            annotations: mutatingHints
        ),
        WASIMCPToolDescriptor(
            name: "afp_manage_entry",
            description: "Create a folder (mkdir), rename, or delete an entry on an active writable AFP session.",
            inputSchema: objSchema(
                properties: [
                    "session_id": ["type": "string"],
                    "action": ["type": "string", "enum": ["mkdir", "rename", "delete"]],
                    "volume": ["type": "string"],
                    "path": ["type": "string"],
                    "destination": ["type": "string", "description": "New name for action='rename'."],
                ],
                required: ["session_id", "action", "path"]
            ),
            annotations: mutatingHints
        ),
        WASIMCPToolDescriptor(
            name: "ana_discover",
            description: "Discover Classic Macs running Apple Network Assistant (NBP 'MLS 2.0', DDP socket 0x27) on the browser virtual AppleTalk LAN.",
            inputSchema: objSchema(properties: [
                "zone": ["type": "string", "description": "AppleTalk zone filter (default '*')."],
                "timeout_seconds": ["type": "number", "description": "Discovery window in seconds (default 2.0)."],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "ana_command",
            description: "Run an Apple Network Assistant (ANA 3.6–4.0) workstation inspection or admin command (status, privileges, inventory, ping, message, lock, unlock, launch, empty_trash, restart, shutdown, sleep, disconnect).",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "NBP 'MLS 2.0' name or AppleTalk net.node[.socket]."],
                    "ana_session_id": ["type": "string"],
                    "action": [
                        "type": "string",
                        "enum": ["status", "privileges", "inventory", "ping", "message", "lock", "unlock", "launch", "empty_trash", "restart", "shutdown", "sleep", "disconnect"],
                    ],
                    "params": ["type": "object"],
                    "credentials": ["type": "object"],
                    "timeout_seconds": ["type": "number"],
                ],
                required: ["action"]
            ),
            annotations: nonDestructiveHints
        ),
        WASIMCPToolDescriptor(
            name: "ana_screenshot",
            description: "Capture a live PNG screenshot of a Classic Mac workstation over Apple Network Assistant screen sharing (opcode 0x23/0x03/0x05), returning geometry JSON and an inline base64 PNG image block.",
            inputSchema: objSchema(properties: [
                "target": ["type": "string", "description": "NBP 'MLS 2.0' workstation name or AppleTalk net.node[.socket]."],
                "ana_session_id": ["type": "string"],
                "control_mode": ["type": "boolean"],
                "keep_session": ["type": "boolean"],
                "refresh": ["type": "boolean"],
                "use_tile_protocol": ["type": "boolean"],
                "timeout_seconds": ["type": "number"],
                "max_width": ["type": "integer"],
                "max_height": ["type": "integer"],
                "credentials": ["type": "object"],
            ]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "ana_input",
            description: "Send live Apple Network Assistant remote mouse and keyboard events (opcode 0x20) to drive a Classic Mac GUI, optionally returning an updated base64 PNG screenshot.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string"],
                    "ana_session_id": ["type": "string"],
                    "action": ["type": "string", "enum": ["move", "click", "double_click", "drag", "key", "type"]],
                    "x": ["type": "integer"],
                    "y": ["type": "integer"],
                    "to_x": ["type": "integer"],
                    "to_y": ["type": "integer"],
                    "steps": ["type": "integer"],
                    "key": ["type": "string"],
                    "text": ["type": "string"],
                    "modifiers": ["type": "array", "items": ["type": "string"]],
                    "capture_screenshot": ["type": "boolean"],
                    "settle_ms": ["type": "integer"],
                    "keep_session": ["type": "boolean"],
                    "max_width": ["type": "integer"],
                    "max_height": ["type": "integer"],
                    "credentials": ["type": "object"],
                    "timeout_seconds": ["type": "number"],
                ],
                required: ["action"]
            ),
            annotations: mutatingHints
        ),
        WASIMCPToolDescriptor(
            name: "ppc_list_ports",
            description: "List linkable Classic Mac applications (PPC Toolbox over AppleTalk ADSP or Mac OS 9 eppc:// over TCP 3031) on a remote host.",
            inputSchema: objSchema(
                properties: [
                    "target": ["type": "string", "description": "NBP 'PPCToolBox' host name, AppleTalk net.node[.socket], or eppc://host[:3031]."],
                    "protocol": ["type": "string", "enum": ["appletalk", "eppc"], "description": "Optional transport override."],
                ],
                required: ["target"]
            ),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "applescript_run",
            description: "Parse and execute (or syntax-check) a Classic Mac OS AppleScript using AfterTalk's pure-Swift AppleScript interpreter inside WebAssembly.",
            inputSchema: objSchema(
                properties: [
                    "script": ["type": "string", "description": "AppleScript source code."],
                    "check_only": ["type": "boolean", "description": "If true, syntax-check only without executing (default false)."],
                ],
                required: ["script"]
            ),
            annotations: nonDestructiveHints
        ),
        WASIMCPToolDescriptor(
            name: "gui_state",
            description: "Inspect live AfterTalk Platinum GUI state: open windows, Finder sessions, discovered Classic Macs, active MCP sessions, and WebMCP registration status.",
            inputSchema: objSchema(properties: [:]),
            annotations: readOnlyHints
        ),
        WASIMCPToolDescriptor(
            name: "gui_action",
            description: "Perform an action in the live AfterTalk Platinum GUI (open_window, close_window, quick_look, refresh_nbp, set_appearance).",
            inputSchema: objSchema(
                properties: [
                    "action": ["type": "string", "enum": ["open_window", "close_window", "quick_look", "refresh_nbp", "set_appearance"]],
                    "window": ["type": "string", "description": "Window name for open_window/close_window: chooser, mcp_activity, settings, mcp_settings, appletalk_tools, script_editor, about."],
                    "item": ["type": "string", "description": "Optional item name for quick_look."],
                    "step": ["type": "integer", "description": "Optional relative step (-1 or +1) for quick_look."],
                    "close": ["type": "boolean", "description": "Close Quick Look when true."],
                    "mode": ["type": "string", "enum": ["light", "dark", "system"], "description": "Appearance mode for set_appearance."],
                ],
                required: ["action"]
            ),
            annotations: nonDestructiveHints
        ),
    ]
}

// MARK: - WebMCP (`navigator.modelContext`) C-ABI Exports

/// Writes the UTF-8 JSON array of registered AfterTalk MCP tools (name, description,
/// JSON Schema `inputSchema`, annotations) into `outPtr`.
///
/// Sizing convention:
/// - Pass `outPtr == nil` or `outCap == 0` to query the exact required byte length.
/// - Pass a buffer with `outCap >= requiredLen` to copy the JSON and receive the byte count.
/// - Returns `-1` if uninitialized or if a non-zero `outCap` is smaller than required.
@_expose(wasm, "aftertalk_mcp_tools_json")
@_cdecl("aftertalk_mcp_tools_json")
func aftertalk_mcp_tools_json(_ outPtr: UnsafeMutableRawPointer?, _ outCap: Int32) -> Int32 {
    guard wasiRuntimeReady else { return -1 }
    let data = MainActor.assumeIsolated {
        WASIMCPBridge.shared.toolsJSONData()
    }
    if outPtr == nil || outCap <= 0 {
        return Int32(data.count)
    }
    guard data.count <= Int(outCap), let outPtr else { return -1 }
    data.withUnsafeBytes { src in
        guard let base = src.baseAddress else { return }
        outPtr.copyMemory(from: base, byteCount: data.count)
    }
    return Int32(data.count)
}

/// Starts an asynchronous AfterTalk MCP tool call against the live WASI virtual AppleTalk
/// services and returns a positive `callId` handle for polling via `aftertalk_mcp_call_poll`.
/// Returns `-1` if the runtime is uninitialized or `nameLen <= 0`.
@_expose(wasm, "aftertalk_mcp_call_start")
@_cdecl("aftertalk_mcp_call_start")
func aftertalk_mcp_call_start(
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ argsPtr: UnsafeRawPointer?,
    _ argsLen: Int32,
    _ clientPtr: UnsafeRawPointer?,
    _ clientLen: Int32
) -> Int32 {
    guard wasiRuntimeReady, nameLen > 0 else { return -1 }
    let name = wasiUTF8String(namePtr, nameLen)
    let argsJSON = wasiUTF8String(argsPtr, argsLen)
    let clientName = wasiUTF8String(clientPtr, clientLen)
    guard !name.isEmpty else { return -1 }
    let callID = MainActor.assumeIsolated {
        WASIMCPBridge.shared.startCall(toolName: name, argsJSON: argsJSON, clientName: clientName)
    }
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
    return callID
}

/// Polls an in-flight WebMCP tool call started with `aftertalk_mcp_call_start`.
///
/// Return value semantics:
/// - `0`: call is still running asynchronously
/// - `> 0`: call finished; when `outPtr == nil` or `outCap == 0`, returns the exact required
///   UTF-8 JSON byte length (without consuming the result); when `outCap >= byteLen`, copies
///   the JSON result into `outPtr`, releases the completed buffer, and returns `byteLen`
/// - `-1`: unknown `callId` or uninitialized runtime
/// - `-2`: non-zero `outCap` was smaller than the completed result length (result retained)
@_expose(wasm, "aftertalk_mcp_call_poll")
@_cdecl("aftertalk_mcp_call_poll")
func aftertalk_mcp_call_poll(
    _ callID: Int32,
    _ outPtr: UnsafeMutableRawPointer?,
    _ outCap: Int32
) -> Int32 {
    guard wasiRuntimeReady else { return -1 }
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
    let wantsCopy = (outPtr != nil && outCap > 0)
    let cap = Int(outCap)
    let outcome: (code: Int32, data: Data?) = MainActor.assumeIsolated {
        guard let state = WASIMCPBridge.shared.peekCall(id: callID) else {
            return (-1, nil)
        }
        guard let data = state else {
            return (0, nil)
        }
        if !wantsCopy {
            return (Int32(data.count), nil)
        }
        guard data.count <= cap else {
            return (-2, nil)
        }
        guard let consumed = WASIMCPBridge.shared.consumeCall(id: callID) else {
            return (-1, nil)
        }
        return (Int32(consumed.count), consumed)
    }
    if let payload = outcome.data, let outPtr {
        payload.withUnsafeBytes { src in
            guard let base = src.baseAddress else { return }
            outPtr.copyMemory(from: base, byteCount: payload.count)
        }
    }
    return outcome.code
}

/// Notifies WASI whether the host browser exposed `navigator.modelContext` (WebMCP) and
/// how many tools were registered, updating AfterTalk's **MCP Activity** window status live.
@_expose(wasm, "aftertalk_mcp_set_browser_status")
@_cdecl("aftertalk_mcp_set_browser_status")
func aftertalk_mcp_set_browser_status(
    _ available: Int32,
    _ registeredCount: Int32,
    _ apiVariantPtr: UnsafeRawPointer?,
    _ apiVariantLen: Int32
) {
    guard wasiRuntimeReady else { return }
    let variant = wasiUTF8String(apiVariantPtr, apiVariantLen)
    MainActor.assumeIsolated {
        wasiAppState?.mcpService.updateBrowserWebMCPStatus(
            supported: available != 0,
            registeredCount: Int(registeredCount),
            apiVariant: variant
        )
    }
}

/// Opens and focuses AfterTalk's **MCP Activity** window on `@MainActor`.
@_expose(wasm, "aftertalk_open_mcp_activity")
@_cdecl("aftertalk_open_mcp_activity")
func aftertalk_open_mcp_activity() {
    guard wasiRuntimeReady else { return }
    MainActor.assumeIsolated {
        wasiAppState?.openMCPActivityWindow()
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

#endif
