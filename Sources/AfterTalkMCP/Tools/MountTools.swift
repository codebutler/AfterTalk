// MountTools.swift
// AfterTalkMCP
//
// The tools that mount AppleShare volumes on this computer (`mount_*`, `unmount_volume`).

#if !os(WASI)
import Foundation
import MCP

/// `mount_list`: lists the mounted volumes.
struct MountListTool: MCPToolHandler {
    let backend: any AfterTalkMCPBackend

    var definition: Tool {
        Tool(
            name: "mount_list",
            description: "List active local OS volume mounts of remote AFP servers and host mount subsystem health (macOS FSKit/Helper or Linux /dev/fuse + fusermount3).",
            inputSchema: objSchema(properties: [:]),
            annotations: [.readOnly, .idempotent, .closedWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { false }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(await backend.listMounts())
    }
}

/// `mount_volume`: mounts a volume.
struct MountVolumeTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "mount_volume",
            description: "Mount a remote Classic Mac AFP volume into the local host filesystem via Linux FUSE 3 (AFPFuse) or macOS FSKit. Remote Mac requirement: built-in File Sharing or AppleShare running on the Classic Mac (same as afp_connect).",
            inputSchema: objSchema(
                properties: [
                    "mount_point": ["type": "string"],
                    "saved_server": ["type": "string"],
                    "transport": transportSchema(),
                    "credentials": credentialSchema(),
                    "volume": ["type": "string"],
                    "read_only": ["type": "boolean"],
                ],
                required: ["mount_point"]
            ),
            annotations: [.nonDestructive, .openWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.mountVolume(
            mountPoint: try reqString(args, "mount_point"),
            savedServer: args["saved_server"]?.stringValue,
            transport: try decodeOpt(TransportSpec.self, args["transport"]),
            credentials: try decodeOpt(CredentialRef.self, args["credentials"]),
            volume: args["volume"]?.stringValue,
            readOnly: args["read_only"]?.boolValue ?? false
        ))
    }
}

/// `unmount_volume`: unmounts a volume.
struct UnmountVolumeTool: MCPToolHandler {
    let standalone: StandaloneMCPBackend

    var definition: Tool {
        Tool(
            name: "unmount_volume",
            description: "Unmount an active local host FUSE or FSKit mount of an AFP volume.",
            inputSchema: objSchema(
                properties: ["mount_point": ["type": "string"]],
                required: ["mount_point"]
            ),
            annotations: [.destructive, .idempotent, .closedWorld]
        )
    }

    func isMutating(_ args: [String: Value]) -> Bool { true }

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        MCPValueCodec.result(try await standalone.unmountVolume(mountPoint: try reqString(args, "mount_point")))
    }
}
#endif
