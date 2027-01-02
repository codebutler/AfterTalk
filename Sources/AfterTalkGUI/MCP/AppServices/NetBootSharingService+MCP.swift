// NetBootSharingService+MCP.swift
// AfterTalkGUI

import AfterTalkDaemon
import AfterTalkMCP
import Foundation
import MCP
import NetBootServer

extension NetBootSharingService: MCPService {
    var mcpName: String { "netboot" }
    var mcpKind: String { "netboot" }

    func mcpStatus() async -> DaemonValue? {
        guard let coordinator = activeCoordinator else { return nil }
        return DaemonServiceSnapshots.encodeNetBootSnapshot(
            await coordinator.snapshot(), config: await coordinator.configuration, serviceID: mcpID
        )
    }

    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? {
        switch call.action {
        case "list_images":
            return try await listImages(call)
        case "reload_images":
            let images = await reloadImages()
            let answer = Self.encode(images: images, bootFiles: await apple2BootFiles, id: call.serviceID)
            return DaemonValue.object(answer).toMCPValue()
        default:
            return nil
        }
    }

    private nonisolated func listImages(_ call: MCPServiceCall) async throws -> MCP.Value {
        let namesFolder = ["images_dir", "clients_dir", "boot_dir"].contains { call.params[$0] != nil }
        guard !namesFolder, let coordinator = await activeCoordinator else {
            // Other folders than the server's, or no server: the app's folders where none are named.
            var folders: [String: MCP.Value] = await MainActor.run {
                [
                    "images_dir": .string(resolvedImagesDirectoryURL.path),
                    "clients_dir": .string(resolvedClientsDirectoryURL.path),
                    "boot_dir": .string(resolvedApple2BootDirectoryURL.path),
                ]
            }
            folders.merge(call.params) { $1 }
            return try await call.performStandalone(with: folders)
        }
        let snapshot = await coordinator.snapshot()
        let clients = await resolvedClientsDirectoryURL
        var answer = Self.encode(images: snapshot.images, bootFiles: await apple2BootFiles, id: call.serviceID)
        answer["client_shadows"] = DaemonValue.fromEncodable(NetBootClientShadowInfo.scan(clientsDirectory: clients))
        return DaemonValue.object(answer).toMCPValue()
    }

    private nonisolated static func encode(
        images: [NetBootImageSet], bootFiles: [A2BootFileInfo], id: String
    ) -> [String: DaemonValue] {
        [
            "service_id": .string(id),
            "images_count": .int(images.count),
            "images": .array(images.map(DaemonServiceSnapshots.encodeNetBootImage)),
            "apple2_boot_files": .array(bootFiles.map(DaemonServiceSnapshots.encodeA2BootFile)),
        ]
    }
}
