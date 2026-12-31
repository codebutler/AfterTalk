// P2PService.swift
// AfterTalkDaemon

#if !os(WASI)

import AppleTalkP2P
import Foundation

/// The connection to trusted peers. There is one for the whole daemon.
actor DaemonPeers {
    private(set) var manager: P2PManager?
    private var isStarted = false

    init(manager: P2PManager?) {
        self.manager = manager
    }

    /// The manager. The first call loads the identity of this computer.
    func loadManager() throws -> P2PManager {
        if let manager { return manager }
        let loaded = P2PManager(identity: try NodeIdentity.loadOrCreate(), trustStore: TrustStore())
        manager = loaded
        return loaded
    }

    func start() async throws {
        let manager = try loadManager()
        guard !isStarted else { return }
        await manager.start()
        isStarted = true
    }

    func stop() async {
        guard let manager, isStarted else { return }
        await manager.stop()
        isStarted = false
    }
}

/// AppleTalk with trusted peers over the internet.
final class P2PService: ManagedService {
    static let kind = DaemonServiceKind.p2p

    let id: String
    private let manager: P2PManager

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let config = start.config
        let peers = start.peers
        id = start.id
        manager = try await peers.loadManager()
        let visibility = config["visibility"]?.stringValue.flatMap { PeerVisibility(rawValue: $0.lowercased()) }
        await manager.updateConfig(announce: visibility != nil) { settings in
            if let visibility { settings.visibility = visibility }
            if let name = config["display_name"]?.stringValue { settings.displayName = name }
            if let zone = config["zone"]?.stringValue { settings.zoneName = zone }
            if let note = config["note"]?.stringValue { settings.note = note }
            if let relays = config["relays"]?.arrayValue?.compactMap(\.stringValue), !relays.isEmpty {
                settings.relays = relays
            }
            if let relayOnly = config["relay_only"]?.boolValue { settings.turnServer.relayOnly = relayOnly }
            if let autoBridge = config["auto_lan_bridge"]?.boolValue { settings.autoLANBridge.enabled = autoBridge }
            if let interfaces = config["auto_lan_bridge_interfaces"]?.arrayValue?.compactMap(\.stringValue) {
                settings.autoLANBridge.interfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(interfaces)
            }
            if let policy = config["privacy_policy"]?.stringValue.flatMap({ RequestPrivacyPolicy(rawValue: $0.lowercased()) }) {
                settings.privacyPolicy = policy
            }
        }
        parts.add { await peers.stop() }
        try await peers.start()
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeP2PSnapshot(
            await manager.snapshot(), config: await manager.currentConfig(), serviceID: id
        )
    }
}

#endif
