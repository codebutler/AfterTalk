// MCPDaemonBridge.swift
// AfterTalkMCP
//
// Bidirectional value & error adapters between `MCP.Value` / `AfterTalkMCPError`
// and `AfterTalkDaemon.DaemonValue` / `DaemonError`, keeping `StandaloneMCPBackend`
// a thin delegate over `DaemonSupervisor`.

#if !os(WASI)

import Foundation
public import MCP
public import AfterTalkDaemon

extension DaemonValue {
    /// Converts an `MCP.Value` into a ``DaemonValue``.
    public static func fromMCPValue(_ value: MCP.Value) -> DaemonValue {
        switch value {
        case .null:
            return .null
        case .bool(let b):
            return .bool(b)
        case .int(let i):
            return .int(i)
        case .double(let d):
            return .double(d)
        case .string(let s):
            return .string(s)
        case .array(let arr):
            return .array(arr.map(DaemonValue.fromMCPValue))
        case .object(let dict):
            return .object(dict.mapValues(DaemonValue.fromMCPValue))
        }
    }

    /// Converts a ``DaemonValue`` into an `MCP.Value`.
    public func toMCPValue() -> MCP.Value {
        switch self {
        case .null:
            return .null
        case .bool(let b):
            return .bool(b)
        case .int(let i):
            return .int(i)
        case .double(let d):
            return .double(d)
        case .string(let s):
            return .string(s)
        case .bytes(let data):
            return .string(data.base64EncodedString())
        case .array(let arr):
            return .array(arr.map { $0.toMCPValue() })
        case .object(let dict):
            return .object(dict.mapValues { $0.toMCPValue() })
        }
    }
}

/// Maps `DaemonError` values onto matching `AfterTalkMCPError` cases so MCP
/// callers observe identical error codes and messages.
func mapDaemonErrorToMCP(_ error: any Error) -> any Error {
    guard let daemonErr = error as? DaemonError else { return error }
    switch daemonErr {
    case .serviceNotFound(let id):
        return AfterTalkMCPError.serviceNotFound(id)
    case .unknownServiceKind(let kind):
        return AfterTalkMCPError.invalidArgument("Unknown service kind '\(kind)'.")
    case .invalidArgument(let msg), .invalidConfig(let msg):
        return AfterTalkMCPError.invalidArgument(msg)
    case .operationFailed(let msg), .unauthorized(let msg):
        return AfterTalkMCPError.operationFailed(msg)
    case .unsupportedSchemaVersion, .configAlreadyExists, .configNotFound, .accessDenied:
        return AfterTalkMCPError.operationFailed(daemonErr.localizedDescription)
    }
}

#endif
