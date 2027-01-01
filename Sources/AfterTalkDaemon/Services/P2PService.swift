// P2PService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPServer
import AppleTalkCore
import AppleTalkP2P
import Foundation

/// The manager of ``DaemonPeers``, once there is one, for code that cannot wait.
final class DaemonPeerLink: Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var current: P2PManager?

    init(_ manager: P2PManager?) { unsafe current = manager }

    var manager: P2PManager? {
        get { lock.withLock { unsafe current } }
        set { lock.withLock { unsafe current = newValue } }
    }

    /// Makes a file server tell peers from local clients, also when the peers' service starts after it.
    func addResolvers(to config: inout AFPServerConfig, audiences: LiveVolumeMetaRegistry) {
        config.sessionOriginResolver = { [self] address in
            manager?.makeAFPSessionOriginResolver()(address) ?? .localLAN
        }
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
    /// The running file servers by service ID. Peers have one address and one socket for files, so they
    /// see only ``offered``.
    private var servers: [String: AFPServerCore] = [:]
    /// Their IDs in the order of their start. A restart keeps the place, so that peers don't get another
    /// server when one of them only moves to another network.
    private var places: [String] = []
    private var restarting: Set<String> = []

    /// The one that was added last.
    var offered: AFPServerCore? { places.last { servers[$0] != nil }.flatMap { servers[$0] } }

    init(manager: P2PManager?) {
        link = DaemonPeerLink(manager)
    }

    var manager: P2PManager? { link.manager }

    /// Lets peers open the volumes of `server` that are meant for them, while the peers' service runs.
    func offer(_ server: AFPServerCore, of serviceID: String) async {
        servers[serviceID] = server
        restarting.remove(serviceID)
        if !places.contains(serviceID) { places.append(serviceID) }
        await attachServer()
    }

    func withdraw(_ server: AFPServerCore, of serviceID: String) async {
        if servers[serviceID] === server {
            servers[serviceID] = nil
            if !restarting.contains(serviceID) { places.removeAll { $0 == serviceID } }
        }
        await attachServer()
    }

    /// Call it before the restart of a service, and again with `false` if that failed.
    func setRestarting(_ serviceID: String, _ isRestarting: Bool) {
        if isRestarting {
            restarting.insert(serviceID)
        } else if restarting.remove(serviceID) != nil, servers[serviceID] == nil {
            places.removeAll { $0 == serviceID }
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

    let id: String
    let manager: P2PManager

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let config = start.config
        let peers = start.peers
        id = start.id
        manager = try await peers.loadManager()
        var newTURNServer = await manager.currentConfig().turnServer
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
            if let visibility { settings.visibility = visibility }
            if let name = config["display_name"]?.stringValue { settings.displayName = name }
            if let zone = config["zone"]?.stringValue { settings.zoneName = zone }
            if let note = config["note"]?.stringValue { settings.note = note }
            if let relays = config["relays"]?.arrayValue?.compactMap(\.stringValue), !relays.isEmpty {
                settings.relays = relays
            }
            settings.turnServer = turnServer
            if let lobby = config["lobby"]?.boolValue { settings.lobbyEnabled = lobby }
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
