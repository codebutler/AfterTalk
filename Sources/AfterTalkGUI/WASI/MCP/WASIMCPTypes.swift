// WASIMCPTypes.swift
// AfterTalkGUI
//
// JSON value and wire models of the browser MCP bridge.

#if os(WASI)

import Foundation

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

    /// Any whole number. `Int` has 32 bits in the browser, so a larger one becomes a double.
    static func number(_ value: some BinaryInteger) -> WASIJSONValue {
        Int(exactly: value).map { .int($0) } ?? .double(Double(value))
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
        case .double(let d): return Int(exactly: d.rounded(.towardZero))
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
    /// The browser should ask the user first (Chrome 154 and later). Chrome doesn't know `destructiveHint`.
    let consequentialHint: Bool
    /// Results hold file names, text and pictures from other computers, so an agent must not follow
    /// instructions in them (Chrome 149 and later).
    var untrustedContentHint = true
}

/// Wire-serializable tool descriptor returned by `aftertalk_mcp_tools_json` and
/// registered directly with `document.modelContext.registerTool(...)`.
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
        case .readOnlyMode(let tool): return "Tool '\(tool)' is blocked because AfterTalk WebMCP is in Read-only mode."
        case .invalidArgument(let msg): return msg
        case .notFound(let msg): return msg
        case .sessionNotFound(let id): return "No active session with id '\(id)'."
        }
    }
}

#endif
