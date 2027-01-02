// P2PService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPServer
import AppleTalkCore
import AppleTalkP2P
import Foundation
import Utilities

/// The manager of ``DaemonPeers``, once there is one, for code that cannot wait.
final class DaemonPeerLink: Sendable {
    private let current: Locked<P2PManager?>

    init(_ manager: P2PManager?) { current = Locked(manager) }

    var manager: P2PManager? {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }

    /// Makes a file server tell peers from local clients, also when the peers' service starts after it.
    func addResolvers(to config: inout AFPServerConfig, audiences: LiveVolumeMetaRegistry) {
        config.sessionOriginResolver = { [self] address in
            manager?.makeAFPSessionOriginResolver()(address) ?? .localLAN
        }
        config.peerLinkVerifier = { [self] opening in manager?.takeDelivery(of: opening) ?? false }
        config.dynamicAccessResolver = { [self] volumeID, origin, user, isGuest in
            guard origin != .localLAN else { return nil }
            // No manager, no peers: not reached. Hidden is the safe answer.
            guard let manager else { return .hidden }
            return manager.makeAFPAccessResolver { audiences.lookup(volumeID: $0) }(volumeID, origin, user, isGuest)
        }
    }
}

/// The connection to trusted peers. There is one for the whole daemon.
actor DaemonPeers {
    nonisolated let link: DaemonPeerLink
    /// This daemon's node on the links to peers, while the peers' service runs.
    nonisolated let node = AppleTalkHostSlot()
    private var isStarted = false
    /// The service that has the connection. A second one would change the settings of the first, and end its
    /// connection when it stops.
    private var owner: String?
    /// The settings before `daemon.json` changed any.
    private var defaultConfig: P2PNodeConfig?
    /// The running file servers by service ID. Peers have one address and one socket for files, so they
    /// see only ``offered``.
    private var servers: [String: AFPServerCore] = [:]
    /// Their IDs in the order of their start. An ID stays here until ``forget(_:)``, so that peers don't get
    /// another server when one of them only restarts.
    private var places: [String] = []
    /// The volumes that each file server had when it was started, by name. Renaming and removing a volume last only
    /// until the service starts again, so these names come back. That is also true for a stopped service.
    private var startVolumes: [String: [String: StartVolume]] = [:]
    /// Volumes that don't come back, by name and with their source. What was set for single peers stays under their
    /// names, in case the owner puts them back into the settings, but no other volume gets it (``claimName(for:)``).
    private var retiredVolumes: [String: String] = [:]

    /// A volume as it was when its service started.
    private struct StartVolume {
        /// 0 for one that is only in the settings of a disabled service.
        let volumeID: UInt16
        /// What the volume shows, see ``DaemonPeers/source(of:)``.
        let source: String
        /// The settings give a disk image no name, so it has the one that is in it.
        let hasOwnName: Bool
    }

    /// What the volumes of the running file servers show, by service ID and volume ID.
    private var sources: [String: [UInt16: String]] = [:]

    /// The one that was added last.
    var offered: AFPServerCore? { places.last { servers[$0] != nil }.flatMap { servers[$0] } }

    init(manager: P2PManager?) {
        link = DaemonPeerLink(manager)
    }

    var manager: P2PManager? { link.manager }

    /// Lets peers open the volumes of `server` that are meant for them, while the peers' service runs.
    ///
    /// - Parameter volumes: What the service was started with, in the order of the volume IDs 1, 2, ...
    func offer(_ server: AFPServerCore, of serviceID: String, volumes: [AFPSharedVolumeConfig]) async {
        servers[serviceID] = server
        sources[serviceID] = Dictionary(uniqueKeysWithValues: zip(UInt16(1)..., volumes.map(Self.source(of:))))
        startVolumes[serviceID] = Dictionary(
            await server.activeVolumes().compactMap { volume in
                let index = Int(volume.volumeID) - 1
                guard volumes.indices.contains(index) else { return nil }
                let settings = volumes[index]
                return (volume.name, StartVolume(
                    volumeID: volume.volumeID, source: Self.source(of: settings), hasOwnName: settings.name.isEmpty
                ))
            },
            uniquingKeysWith: { first, _ in first }
        )
        for name in startVolumes[serviceID, default: [:]].keys { retiredVolumes[name] = nil }
        if !places.contains(serviceID) { places.append(serviceID) }
        await attachServer()
    }

    func withdraw(_ server: AFPServerCore, of serviceID: String) async {
        if servers[serviceID] === server { (servers[serviceID], sources[serviceID]) = (nil, nil) }
        await attachServer()
    }

    /// What peers may do. Without a manager it is only on disk, where it stays until the peers' service starts.
    private var trustStore: TrustStore? {
        if let manager { return manager.trustStore }
        let saved = TrustStore.defaultStorageURL
        return FileManager.default.fileExists(atPath: saved.path) ? TrustStore(storageURL: saved) : nil
    }

    /// Whether a volume other than `volumeID` of `server` is named `name`, on any server, or will be when its
    /// service starts again.
    func isVolumeName(_ name: String, usedBesides volumeID: UInt16?, of server: AFPServerCore) async -> Bool {
        for other in servers.values {
            for volume in await other.activeVolumes() where !(other === server && volume.volumeID == volumeID) {
                if volume.name.caseInsensitiveCompare(name) == .orderedSame { return true }
            }
        }
        for (serviceID, volumes) in startVolumes {
            for (startName, volume) in volumes where !(servers[serviceID] === server && volume.volumeID == volumeID) {
                if startName.caseInsensitiveCompare(name) == .orderedSame { return true }
            }
        }
        return false
    }

    /// Whether `volume` would get the name, and so the peers, of another volume that is shared now or that a service
    /// was started with. What was set for those peers stays when that one is removed, because it comes back.
    func takesName(_ volume: AFPSharedVolumeConfig) async -> Bool {
        let source = Self.source(of: volume)
        for (serviceID, server) in servers {
            for other in await server.activeVolumes() where other.name.caseInsensitiveCompare(volume.name) == .orderedSame {
                if sources[serviceID]?[other.volumeID] != source { return true }
            }
        }
        return startVolumes.values.contains { volumes in
            volumes.contains { $0.key.caseInsensitiveCompare(volume.name) == .orderedSame && $0.value.source != source }
        }
    }

    /// Call it before `volume` is added to the running server of `serviceID` with the ID `volumeID`: if its name was
    /// that of another volume, which is gone, that one's peers must not have the access to this one.
    func claimName(for volume: AFPSharedVolumeConfig, volumeID: UInt16, of serviceID: String) async {
        sources[serviceID]?[volumeID] = Self.source(of: volume)
        guard let source = retiredVolumes[volume.name], source != Self.source(of: volume) else { return }
        retiredVolumes[volume.name] = nil
        await dropPeerAccess(to: volume.name)
    }

    private static func source(of volume: AFPSharedVolumeConfig) -> String {
        if let remote = volume.remoteAFPConfig { return "\(remote.host):\(remote.port)/\(remote.remoteVolume)" }
        return URL(fileURLWithPath: volume.path).standardizedFileURL.path
    }

    /// Gives a volume that is being renamed what its owner set for single peers, which is kept by name. Call
    /// ``dropPeerAccess(to:)`` for the old name after the change, so that no peer has the volume's general access
    /// in between.
    func copyPeerAccess(from oldName: String, to newName: String) {
        trustStore?.copyShareOverrides(from: oldName, to: newName)
    }

    /// Forgets what was set for single peers on the volume `name`, unless a server still has one of that name
    /// or will have it when its service starts again: that volume must not come back without its limits.
    func dropPeerAccess(to name: String) async {
        guard !startVolumes.values.contains(where: { $0[name] != nil }) else { return }
        for server in servers.values where await server.activeVolumes().contains(where: { $0.name == name }) { return }
        trustStore?.removeShareOverrides(shareName: name)
    }

    /// Ends the place of a service that was stopped for good: its next start counts as a new one.
    ///
    /// - Parameter volumes: Those that it still has in the settings, and that can come back; `nil` for all.
    func forget(_ serviceID: String, keeping volumes: [AFPSharedVolumeConfig]?) {
        // It may have been started again already.
        guard servers[serviceID] == nil else { return }
        places.removeAll { $0 == serviceID }
        guard let volumes else { return }
        let known = startVolumes[serviceID] ?? [:]
        var kept: [String: StartVolume] = [:]
        // The settings can have new names too.
        for volume in volumes {
            let source = Self.source(of: volume)
            if volume.name.isEmpty {
                // Its own name is only known if it had no other one before. Without it, all its names may be the one.
                let names = known.filter { $0.value.source == source }
                let own = names.filter(\.value.hasOwnName)
                kept.merge(own.isEmpty ? names : own) { first, _ in first }
            } else {
                kept[volume.name] = StartVolume(volumeID: 0, source: source, hasOwnName: false)
            }
        }
        startVolumes[serviceID] = kept.isEmpty ? nil : kept
        for (name, volume) in known where kept[name]?.source != volume.source && retiredVolumes[name] == nil {
            // An earlier entry is the last volume of that name that peers could open. This one never started.
            retiredVolumes[name] = volume.source
        }
    }

    private func attachServer() async {
        await manager?.attachAFPServer(offered, offersToPeers: true)
    }

    /// The manager. The first call loads the identity of this computer.
    func loadManager() throws -> P2PManager {
        if let manager { return manager }
        let loaded = P2PManager(identity: try NodeIdentity.loadOrCreate(), trustStore: TrustStore())
        link.manager = loaded
        return loaded
    }

    /// Gives the connection to a service until ``release()``.
    func claim(for id: String) throws {
        if let owner {
            throw DaemonError.operationFailed("Peers are already connected by the service '\(owner)'. Stop it first.")
        }
        owner = id
    }

    func release() {
        owner = nil
    }

    /// What applies where the settings of the service say nothing. The manager outlives the service, so it can
    /// still have what an earlier version of the settings said.
    func defaultConfig(of manager: P2PManager) async -> P2PNodeConfig {
        if let defaultConfig { return defaultConfig }
        let config = await manager.currentConfig()
        defaultConfig = config
        return config
    }

    /// - Parameter networks: Where Macs find the Lobby.
    func start(on networks: AppleTalkNetworks) async throws {
        let manager = try loadManager()
        guard !isStarted else { return }
        await attachServer()
        await manager.start()
        await manager.openLobbyRoom(on: networks)
        isStarted = true
        // Printers follow the host. The file server is attached above.
        node.host = try await manager.startAppleTalkNode()
    }

    func stop() async {
        guard let manager, isStarted else { return }
        node.host = nil
        await manager.stop()
        isStarted = false
    }
}

/// AppleTalk with trusted peers over the internet.
final class P2PService: ManagedService {
    static let kind = DaemonServiceKind.p2p
    static let fileParameters = ["picture", "file", "folder"]
    static func defaultFolders(for action: String) -> [String: String] {
        action == "save_file" ? ["folder": PeerFiles.downloads.path] : [:]
    }

    let id: String
    let manager: P2PManager

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let config = start.config
        let peers = start.peers
        id = start.id
        try await peers.claim(for: start.id)
        parts.add { await peers.release() }
        manager = try await peers.loadManager()
        let defaults = await peers.defaultConfig(of: manager)
        var newTURNServer = defaults.turnServer
        try newTURNServer.update(
            server: config["turn_server"]?.stringValue,
            username: config["turn_username"]?.stringValue,
            password: config["turn_password"]?.stringValue,
            relayOnly: config["relay_only"]?.boolValue
        )
        let turnServer = newTURNServer
        let visibility = try PeerVisibility.setting(config["visibility"]?.stringValue, named: "visibility")
        let privacyPolicy = try RequestPrivacyPolicy.setting(config["privacy_policy"]?.stringValue, named: "privacy_policy")
        await manager.updateConfig(announce: visibility != nil) { settings in
            settings = defaults
            if let visibility { settings.visibility = visibility }
            settings.displayName = start.computerName
            if let zone = config["zone"]?.stringValue { settings.zoneName = zone }
            if let note = config["note"]?.stringValue { settings.note = note }
            if let relays = config["relays"]?.arrayValue?.compactMap(\.stringValue), !relays.isEmpty {
                settings.relays = relays
            }
            settings.turnServer = turnServer
            if let lobby = config["lobby"]?.boolValue { settings.lobbyEnabled = lobby }
            if let anyone = config["lobby_messages_from_anyone"]?.boolValue { settings.lobbyMessagesFromAnyone = anyone }
            if let autoBridge = config["auto_lan_bridge"]?.boolValue { settings.autoLANBridge.enabled = autoBridge }
            if let interfaces = config["auto_lan_bridge_interfaces"]?.arrayValue?.compactMap(\.stringValue) {
                settings.autoLANBridge.interfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(interfaces)
            }
            if let privacyPolicy { settings.privacyPolicy = privacyPolicy }
        }
        parts.add { await peers.stop() }
        try await peers.start(on: start.networks(nil))
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeP2PSnapshot(
            await manager.snapshot(), config: await manager.currentConfig(), serviceID: id
        )
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        try await ChatRoomActions.perform(action.name, action.params, inLobbyOf: manager).map(answer)
    }
}

#endif
