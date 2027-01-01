// WASIMCPBridge+Support.swift
// AfterTalkGUI
//
// Argument checks and result formatting shared by the tools.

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

extension WASIMCPBridge {
    // MARK: - Formatting & Validation Helpers

    func reqString(_ args: [String: WASIJSONValue], _ key: String) throws -> String {
        guard let str = args[key]?.stringValue, !str.isEmpty else {
            throw WASIMCPError.invalidArgument("Missing required string parameter '\(key)'.")
        }
        return str
    }

    func reqInt(_ args: [String: WASIJSONValue], _ key: String) throws -> Int {
        guard let val = args[key]?.intValue else {
            throw WASIMCPError.invalidArgument("Missing required integer parameter '\(key)'.")
        }
        return val
    }

    /// Decodes an optional base64 argument.
    static func optionalBase64(_ args: [String: WASIJSONValue], _ key: String) throws -> Data? {
        guard let text = args[key]?.stringValue, !text.isEmpty else { return nil }
        guard let data = Data(base64Encoded: text) else {
            throw WASIMCPError.invalidArgument("Invalid base64 in '\(key)'.")
        }
        return data
    }

    /// Decodes the optional `finder_info` of a copied file or folder.
    static func optionalFinderInfo(_ args: [String: WASIJSONValue]) throws -> FinderInfo? {
        guard let raw = try optionalBase64(args, "finder_info") else { return nil }
        guard var info = FinderInfo(parsing: raw) else {
            throw WASIMCPError.invalidArgument("'finder_info' must hold 32 bytes.")
        }
        // The Finder of the receiving Mac has not seen this copy yet (*Inside Macintosh: Macintosh
        // Toolbox Essentials*, p. 7-49, `hasBeenInited`).
        info.finderFlags.remove(.hasBeenInited)
        return info
    }

    /// A path on a volume, starting with "/", or "" for its root. Spaces stay: a Mac name may begin or end with one.
    static func normalizeAFPPath(_ raw: String) -> String {
        if raw.isEmpty || raw == "/" || raw == ":" {
            return ""
        }
        if !raw.contains("/") && raw.contains(":") {
            let converted = raw.split(separator: ":").map(String.init).joined(separator: "/")
            return "/" + converted
        }
        return raw.hasPrefix("/") ? raw : ("/" + raw)
    }

    static func encodeAFPFileInfo(_ item: AFPFileInfo) -> WASIJSONValue {
        .object([
            "name": .string(item.name),
            "node_id": .number(item.nodeID),
            "parent_directory_id": .number(item.parentDirectoryID),
            "is_directory": .bool(item.isDirectory),
            "data_fork_length": .int(Int(clamping: item.dataForkLength)),
            "resource_fork_length": .int(Int(clamping: item.resourceForkLength)),
            "file_type": item.finderInfo.map { .string($0.fileType.stringValue) } ?? .null,
            "creator": item.finderInfo.map { .string($0.creator.stringValue) } ?? .null,
            "is_invisible": .bool(item.finderInfo?.finderFlags.contains(.isInvisible) ?? false),
            "modified_timestamp": item.modificationDate.map { .double($0.timeIntervalSince1970) } ?? .null,
        ])
    }

    static func looksLikeText(_ data: Data) -> Bool {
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

    static func decodeHexOrBase64(_ input: String) throws -> Data {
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

    static func isMutatingCall(tool: String, args: [String: WASIJSONValue]) -> Bool {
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

    static func summarizeArgs(_ args: [String: WASIJSONValue]) -> String {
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
}

#endif
