// ANAToolRequests.swift
// AfterTalkMCP
//
// The arguments of the Apple Network Assistant tools with many options, decoded once from the
// tool call and passed unchanged through every `AfterTalkMCPBackend`.

#if !os(WASI)

import Foundation
import MCP

/// Arguments of `ana_screenshot`, documented in its tool schema.
public struct ANAScreenshotRequest: Sendable {
    public let target: String?
    public let anaSessionID: String?
    public let controlMode: Bool
    public let keepSession: Bool
    public let refresh: Bool
    public let useTileProtocol: Bool?
    public let timeoutSeconds: Double
    public let maxWidth: Int?
    public let maxHeight: Int?
    public let transport: TransportSpec?
    public let credentials: CredentialRef?

    init(_ args: [String: Value]) throws {
        target = args["target"]?.stringValue
        anaSessionID = args["ana_session_id"]?.stringValue
        controlMode = args["control_mode"]?.boolValue ?? false
        keepSession = args["keep_session"]?.boolValue ?? false
        refresh = args["refresh"]?.boolValue ?? false
        useTileProtocol = args["use_tile_protocol"]?.boolValue
        timeoutSeconds = MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 4.0)
        maxWidth = args["max_width"]?.intValue
        maxHeight = args["max_height"]?.intValue
        transport = try MCPToolRegistrar.decodeOpt(TransportSpec.self, args["transport"])
        credentials = try MCPToolRegistrar.decodeOpt(CredentialRef.self, args["credentials"])
    }
}

/// Arguments of `ana_input`, documented in its tool schema.
public struct ANAInputRequest: Sendable {
    public let target: String?
    public let anaSessionID: String?
    public let action: String
    public let x: Int?
    public let y: Int?
    public let toX: Int?
    public let toY: Int?
    public let steps: Int?
    public let key: String?
    public let text: String?
    public let modifiers: [String]?
    public let captureScreenshot: Bool
    public let settleMilliseconds: Int?
    public let keepSession: Bool
    public let maxWidth: Int?
    public let maxHeight: Int?
    public let transport: TransportSpec?
    public let credentials: CredentialRef?
    public let timeoutSeconds: Double

    init(_ args: [String: Value]) throws {
        target = args["target"]?.stringValue
        anaSessionID = args["ana_session_id"]?.stringValue
        action = try MCPToolRegistrar.reqString(args, "action")
        x = args["x"]?.intValue
        y = args["y"]?.intValue
        toX = args["to_x"]?.intValue
        toY = args["to_y"]?.intValue
        steps = args["steps"]?.intValue
        key = args["key"]?.stringValue
        text = args["text"]?.stringValue
        modifiers = args["modifiers"]?.arrayValue?.compactMap(\.stringValue)
        captureScreenshot = args["capture_screenshot"]?.boolValue ?? false
        settleMilliseconds = args["settle_ms"]?.intValue
        keepSession = args["keep_session"]?.boolValue ?? true
        maxWidth = args["max_width"]?.intValue
        maxHeight = args["max_height"]?.intValue
        transport = try MCPToolRegistrar.decodeOpt(TransportSpec.self, args["transport"])
        credentials = try MCPToolRegistrar.decodeOpt(CredentialRef.self, args["credentials"])
        timeoutSeconds = MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 4.0)
    }
}

/// Arguments of `ana_share_screen`, documented in its tool schema.
public struct ANAShareScreenRequest: Sendable {
    public let target: String?
    public let anaSessionID: String?
    public let source: String?
    public let listSources: Bool
    public let imagePath: String?
    public let imageBase64: String?
    public let displayIndex: Int?
    public let displayName: String?
    public let windowID: String?
    public let windowTitle: String?
    public let mode: String?
    public let fps: Double?
    public let durationSeconds: Double
    public let scaleToFit: Bool
    public let keepSession: Bool
    public let transport: TransportSpec?
    public let credentials: CredentialRef?
    public let timeoutSeconds: Double

    init(_ args: [String: Value]) throws {
        target = args["target"]?.stringValue
        anaSessionID = args["ana_session_id"]?.stringValue
        source = args["source"]?.stringValue
        listSources = args["list_sources"]?.boolValue ?? false
        imagePath = args["image_path"]?.stringValue
        imageBase64 = args["image_base64"]?.stringValue
        displayIndex = args["display_index"]?.intValue
        displayName = args["display_name"]?.stringValue
        windowID = args["window_id"]?.stringValue
        windowTitle = args["window_title"]?.stringValue
        mode = args["mode"]?.stringValue
        fps = args["fps"]?.numericDoubleValue
        durationSeconds = MCPArgument.boundedSeconds(args["duration_seconds"]?.numericDoubleValue ?? 3.0)
        scaleToFit = args["scale_to_fit"]?.boolValue ?? true
        keepSession = args["keep_session"]?.boolValue ?? false
        transport = try MCPToolRegistrar.decodeOpt(TransportSpec.self, args["transport"])
        credentials = try MCPToolRegistrar.decodeOpt(CredentialRef.self, args["credentials"])
        timeoutSeconds = MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 5.0)
    }
}

/// Arguments of `ana_copy_items`, documented in its tool schema.
public struct ANACopyItemsRequest: Sendable {
    public let target: String?
    public let anaSessionID: String?
    public let localPaths: [String]
    public let destination: String?
    public let conflictPolicy: String?
    public let copyAndOpen: Bool
    public let unwrapArchives: Bool
    public let fileType: String?
    public let creator: String?
    public let transport: TransportSpec?
    public let credentials: CredentialRef?
    public let timeoutSeconds: Double

    init(_ args: [String: Value]) throws {
        target = args["target"]?.stringValue
        anaSessionID = args["ana_session_id"]?.stringValue
        localPaths = args["local_paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
        destination = args["destination"]?.stringValue
        conflictPolicy = args["conflict_policy"]?.stringValue
        copyAndOpen = args["copy_and_open"]?.boolValue ?? false
        unwrapArchives = args["unwrap_archives"]?.boolValue ?? true
        fileType = args["file_type"]?.stringValue
        creator = args["creator"]?.stringValue
        transport = try MCPToolRegistrar.decodeOpt(TransportSpec.self, args["transport"])
        credentials = try MCPToolRegistrar.decodeOpt(CredentialRef.self, args["credentials"])
        timeoutSeconds = MCPArgument.boundedSeconds(args["timeout_seconds"]?.numericDoubleValue ?? 10.0)
    }
}

#endif
