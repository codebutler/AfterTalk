// AfterTalkMCPBackend.swift
// AfterTalkMCP
//
// What the MCP tools need from the program that hosts them, plus the generic
// MCPInspectable GUI state protocol and JSON / CallTool.Result encoding helpers.

#if !os(WASI)
public import Foundation
public import MCP

// MARK: - Generic Platinum GUI Inspection Protocol

/// Protocol adopted by `AfterTalkGUI` subsystems (`AppState`, `BrowserSession`,
/// Chooser, Settings, Packet Monitor, Services, etc.) so new screens appear
/// automatically under `aftertalk://gui/state/{namespace}` with zero new `gui_*` tools.
@MainActor
public protocol MCPInspectable: AnyObject {
    /// Top-level key inside the generic `aftertalk://gui/state` JSON tree.
    var mcpNamespace: String { get }
    /// Returns a JSON-encodable snapshot of this subsystem's live state.
    func mcpSnapshotValue() -> Value
}

// MARK: - JSON / MCP.Value Conversion Helpers

/// Helper utilities for converting between `Encodable`/`Decodable` Swift models,
/// `MCP.Value`, and dual `CallTool.Result` responses (`structuredContent` + `TextContent`).
public enum MCPValueCodec {
    private static let iso8601Encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    private static let prettyEncoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }()

    private static let iso8601Decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    /// Encodes any `Encodable` value into an `MCP.Value`.
    public static func encodeValue<T: Encodable>(_ item: T) -> Value {
        guard let data = try? iso8601Encoder.encode(item),
              let val = try? JSONDecoder().decode(Value.self, from: data) else {
            return .null
        }
        return val
    }

    /// Encodes any `Encodable` value into a pretty-printed UTF-8 JSON string.
    public static func encodePrettyJSON<T: Encodable>(_ item: T) -> String {
        guard let data = try? prettyEncoder.encode(item),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    /// Decodes an arguments dictionary (`[String: Value]`) into a strongly typed `Decodable` struct.
    public static func decodeArguments<T: Decodable>(_ type: T.Type, from arguments: [String: Value]) throws -> T {
        let data = try JSONEncoder().encode(Value.object(arguments))
        return try iso8601Decoder.decode(T.self, from: data)
    }

    /// Builds a standard dual-format `CallTool.Result` with both `structuredContent`
    /// and a concise human/LLM-readable `TextContent` block (plus optional multimodal media blocks).
    public static func result<T: Encodable>(
        _ payload: T,
        summary: String? = nil,
        extraContent: [Tool.Content] = []
    ) -> CallTool.Result {
        let structured = encodeValue(payload)
        let text = summary ?? encodePrettyJSON(payload)
        var blocks: [Tool.Content] = [.text(text)]
        blocks.append(contentsOf: extraContent)
        return CallTool.Result(content: blocks, structuredContent: structured, isError: false)
    }

    /// Builds the answer of a tool that returns a picture, if there is one.
    static func result(_ payload: Value, png: Data?) -> CallTool.Result {
        result(payload, extraContent: png.map { [.image($0, mimeType: "image/png")] } ?? [])
    }

    /// Walks a JSON-pointer / slash-or-dot path inside an `MCP.Value` tree.
    public static func slice(_ root: Value, path: String?) -> Value? {
        guard let rawPath = path?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty, rawPath != "/" else {
            return root
        }
        let cleaned = rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath
        let segments = cleaned.split(whereSeparator: { $0 == "/" || $0 == "." }).map(String.init)
        var current = root
        for seg in segments {
            switch current {
            case .object(let dict):
                guard let next = dict[seg] else { return nil }
                current = next
            case .array(let arr):
                guard let idx = Int(seg), idx >= 0, idx < arr.count else { return nil }
                current = arr[idx]
            default:
                return nil
            }
        }
        return current
    }
}

// MARK: - Backend Protocol

/// What the MCP tools and resources need from the program that hosts them.
///
/// It holds only the calls whose answer depends on the desktop app. ``StandaloneMCPBackend`` answers
/// them without the app, `GUIMCPBackend` with it. Every other tool calls ``standalone`` directly, so
/// a new one belongs there and not here.
public protocol AfterTalkMCPBackend: Sendable {
    /// Does everything that does not depend on the desktop app.
    var standalone: StandaloneMCPBackend { get }

    func capabilitiesSnapshot() async -> Value

    // MARK: AFP sessions and mounts
    func sessionsSnapshot() async -> Value
    func connectAFP(
        savedServer: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        volume: String?,
        readOnly: Bool?,
        openInGUI: Bool,
        uam: String?
    ) async throws -> Value
    func listMounts() async -> Value

    // MARK: Packet monitor
    func queryPackets(
        packetID: String?,
        protocols: [String]?,
        search: String?,
        source: String?,
        destination: String?,
        sinceID: UInt64?,
        limit: Int,
        includeDetails: Bool,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value
    func packetsResourceSnapshot() async -> Value

    // MARK: Services
    func listServices(kind: String?) async -> Value
    func startService(kind: String, config: [String: Value]?, serviceID: String?) async throws -> Value
    func stopService(serviceID: String, graceSeconds: Int?, message: String?) async throws -> Value
    func serviceStatus(serviceID: String) async throws -> Value
    func serviceAction(serviceID: String, action: String, params: [String: Value]?) async throws -> Value

    // MARK: Peers
    func p2pStatus(includeDirectory: Bool, query: String?, accessFilter: String?) async throws -> Value
    func p2pConfigure(params: [String: Value]) async throws -> Value
    func p2pPeerAction(
        action: String,
        peerID: String?,
        greeting: String?,
        expiresHours: Double?,
        permissions: [String: Value]?,
        shareOverrides: [String: String]?
    ) async throws -> Value

    // MARK: The app's windows
    func guiGetState(path: String?) async throws -> Value
    func guiDispatch(action: String, params: [String: Value]?) async throws -> Value
    func guiScreenshot(windowID: String?) async throws -> (payload: Value, pngData: Data)
}
#endif
