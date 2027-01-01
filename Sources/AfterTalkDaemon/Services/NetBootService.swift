// NetBootService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPSession
import Foundation
import NetBootServer

/// Starts Macs and Apple IIs over the network.
final class NetBootService: ManagedService {
    static let kind = DaemonServiceKind.netboot

    let id: String
    private let coordinator: NetBootServerCoordinator

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let config = try DaemonServiceConfigParser.parseNetBoot(start.config, secrets: start.secrets)
        let coordinator = NetBootServerCoordinator(
            configuration: config,
            appleTalkSocketIOFactory: Self.makeAppleTalkSocketIOFactory(
                useXPC: start.options.useXPC,
                receiveInterface: start.defaultReceiveInterface
            )
        )
        parts.add { await coordinator.stop() }
        _ = try await coordinator.start()
        id = start.id
        self.coordinator = coordinator
    }

    /// Builds the per-socket AppleTalk I/O factory for Apple II `a2boot` + paired AFP startup volume,
    /// honoring daemon XPC helper mode so single-socket transports open separate handles for `a2boot`
    /// and AFP (socket 250).
    static func makeAppleTalkSocketIOFactory(
        useXPC: Bool,
        receiveInterface: String? = nil
    ) -> NetBootServerCoordinator.AppleTalkSocketIOFactory {
        AppleTalkDatagramOpener.makeInterfaceSocketIOFactory(
            mode: useXPC ? .xpc : .standalone,
            receiveInterface: receiveInterface,
            isServerNode: true
        )
    }

    func status() async -> DaemonValue {
        let config = await coordinator.configuration
        return DaemonServiceSnapshots.encodeNetBootSnapshot(await coordinator.snapshot(), config: config, serviceID: id)
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        switch action.name {
        case "reload_images":
            let images = await coordinator.reloadImages()
            let bootFiles = await coordinator.snapshot().apple2?.bootFiles ?? []
            return answer(Self.encode(images: images, bootFiles: bootFiles))
        // With one of these folders it is not about this service: `performWithoutService`.
        case "list_images" where ["images_dir", "clients_dir", "boot_dir"].allSatisfy { action.params[$0] == nil }:
            let snapshot = await coordinator.snapshot()
            let config = await coordinator.configuration
            var fields = Self.encode(
                images: snapshot.images,
                bootFiles: snapshot.apple2?.bootFiles
                    ?? A2BootBlockStore.load(fromDirectory: config.apple2.bootDirectory ?? config.imagesDirectory).metadata
            )
            fields["client_shadows"] = Self.clientShadows(in: config.clientsDirectory, orBeside: config.imagesDirectory)
            return answer(fields)
        default:
            return nil
        }
    }

    static func performWithoutService(_ action: ServiceAction) async throws -> DaemonValue? {
        guard action.name == "list_images" else { return nil }
        func folder(_ name: String) -> URL? {
            action.params[name]?.stringValue.map { URL(fileURLWithPath: DaemonConfigStore.expandPath($0), isDirectory: true) }
        }
        let imagesFolder = folder("images_dir")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("NetBoot", isDirectory: true)
        var fields = encode(
            images: await NetBootImageManager(imagesDirectory: imagesFolder).discoverImages(),
            bootFiles: A2BootBlockStore.load(fromDirectory: folder("boot_dir") ?? imagesFolder).metadata
        )
        fields["images_dir"] = .string(imagesFolder.path)
        fields["client_shadows"] = clientShadows(in: folder("clients_dir"), orBeside: imagesFolder)
        return .object(fields)
    }

    private static func encode(images: [NetBootImageSet], bootFiles: [A2BootFileInfo]) -> [String: DaemonValue] {
        [
            "images_count": .int(images.count),
            "images": .array(images.map(DaemonServiceSnapshots.encodeNetBootImage)),
            "apple2_boot_files": .array(bootFiles.map(DaemonServiceSnapshots.encodeA2BootFile)),
        ]
    }

    private static func clientShadows(in folder: URL?, orBeside imagesFolder: URL) -> DaemonValue {
        DaemonValue.fromEncodable(NetBootClientShadowInfo.scan(
            clientsDirectory: folder ?? imagesFolder.appendingPathComponent("NetBootClients", isDirectory: true)
        ))
    }
}

#endif
