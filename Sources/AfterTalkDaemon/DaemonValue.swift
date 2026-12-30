// DaemonValue.swift
// AfterTalkDaemon
//
// Platform-neutral, WASI-compatible dynamic value representation used for
// declarative service configurations inside `daemon.json`, runtime status
// details, and Phase 1+ CBOR control-plane payloads.

public import Foundation

/// Dynamic, strictly `Sendable` and `Codable` value tree used for service
/// configurations, status details, and RPC parameters in `AfterTalkDaemon`.
///
/// Mirrors JSON/CBOR scalar and container types without coupling `AfterTalkDaemon`
/// to `MCP.Value`, allowing `AfterTalkGUI.wasm` (WASI), `AfterTalkCLI`,
/// `AfterTalkGUI`, and `AfterTalkMCP` to share one canonical representation.
public enum DaemonValue: Sendable, Equatable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case bytes(Data)
    case array([DaemonValue])
    case object([String: DaemonValue])

    // MARK: - Typed Accessors

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d):
            // `Double(Int.max)` rounds up to 2^63, which `Int(_:)` traps on. `Int(exactly:)`
            // rejects that, fractions, NaN and infinities.
            return Int(exactly: d)
        default:
            return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var bytesValue: Data? {
        switch self {
        case .bytes(let d): return d
        case .string(let s): return Data(base64Encoded: s)
        default: return nil
        }
    }

    public var arrayValue: [DaemonValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }

    public var objectValue: [String: DaemonValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    public subscript(key: String) -> DaemonValue? {
        guard case .object(let dict) = self else { return nil }
        return dict[key]
    }

    // MARK: - Codable (JSON-compatible; raw bytes preserved in CBOR)

    public init(from decoder: any Decoder) throws {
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
        } else if let data = try? container.decode(Data.self) {
            self = .bytes(data)
        } else if let arr = try? container.decode([DaemonValue].self) {
            self = .array(arr)
        } else if let dict = try? container.decode([String: DaemonValue].self) {
            self = .object(dict)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported DaemonValue payload."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .bytes(let data):
            try container.encode(data)
        case .array(let arr):
            try container.encode(arr)
        case .object(let dict):
            try container.encode(dict)
        }
    }

    /// Encodes any `Encodable` value into a `DaemonValue` tree using ISO-8601 dates.
    public static func fromEncodable<T: Encodable>(_ value: T) -> DaemonValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value) else { return .null }
        let decoder = JSONDecoder()
        return (try? decoder.decode(DaemonValue.self, from: data)) ?? .null
    }
}

// MARK: - ExpressibleBy Literals

extension DaemonValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension DaemonValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension DaemonValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension DaemonValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension DaemonValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension DaemonValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: DaemonValue...) { self = .array(elements) }
}

extension DaemonValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, DaemonValue)...) {
        var dict: [String: DaemonValue] = [:]
        dict.reserveCapacity(elements.count)
        for (k, v) in elements { dict[k] = v }
        self = .object(dict)
    }
}
