// ToolArguments.swift
// AfterTalkMCP
//
// Reads the arguments that a client passed to a tool.

#if !os(WASI)
import Foundation
import MCP

/// A string that must be there. It may be empty only when `allowingEmpty` is set.
func reqString(_ args: [String: Value], _ key: String, allowingEmpty: Bool = false) throws -> String {
    guard let str = args[key]?.stringValue, allowingEmpty || !str.isEmpty else {
        throw AfterTalkMCPError.invalidArgument("Missing required string parameter '\(key)'.")
    }
    return str
}

/// Decodes an optional object argument. Returns `nil` only when it was omitted or `null`.
///
/// A malformed object is an error: ignoring it would, for example, sign in as guest or use the
/// default network instead of the requested one.
func decodeOpt<T: Decodable>(_ type: T.Type, _ value: Value?) throws -> T? {
    guard let value, !value.isNull else { return nil }
    let decoded: T
    do {
        decoded = try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    } catch {
        let name = T.self == TransportSpec.self ? "TransportSpec" : "\(T.self)"
        throw AfterTalkMCPError.invalidArgument("Malformed \(name) object: \(describeDecodingError(error))")
    }
    if let credentials = decoded as? CredentialRef {
        try credentials.validatePasswordSources()
    }
    return decoded
}

private func describeDecodingError(_ error: any Error) -> String {
    guard let error = error as? DecodingError else { return error.localizedDescription }
    switch error {
    case .keyNotFound(let key, _):
        return "missing '\(key.stringValue)'."
    case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? context.debugDescription : "'\(path)': \(context.debugDescription)"
    @unknown default:
        return error.localizedDescription
    }
}

func resolveFileTargetArg(_ args: [String: Value], allowRootDefault: Bool = false) throws -> FileTarget {
    if let tVal = args["target"], let target = try decodeOpt(FileTarget.self, tVal) {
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

extension Value {
    /// Coerce any JSON numeric value (`.double` or `.int`) to `Double`.
    ///
    /// `JSONEncoder` serializes whole-number `Double` values such as `10.0` as `10`,
    /// which `MCP.Value.init(from:)` decodes as `.int(10)`. Reading `.doubleValue`
    /// directly returns `nil` for `.int`, silently discarding caller-supplied numeric
    /// arguments (e.g. `timeout_seconds: 10.0` falling back to `3.0`).
    var numericDoubleValue: Double? {
        if let d = doubleValue { return d }
        if let i = intValue { return Double(i) }
        return nil
    }
}
#endif
