// GameLobbyWatcher.swift
// AfterTalkGUI
//
// Watches the network games on the Network Map: their round-trip time, and priority for their packets.

import AfterTalkClient
import AppleTalkCore
import Foundation

@MainActor
final class GameLobbyWatcher {
    /// Round-trip time of each game host, by `net.node`.
    private(set) var latencyByNodeKey: [String: NetworkMapGameLatencyMetrics] = [:]
    /// Screenshots show made-up times, and nothing is sent.
    private(set) var isDemo = false

    /// Hosts whose latency is measured, and sockets that get priority. Kept to act only on a change.
    private var targets: [NetworkMapGameLatencyMonitor.Target] = []
    private var prioritized: (count: Int, sockets: Set<UInt8>) = (0, [])
    /// Made when the first game appears.
    private var monitor: NetworkMapGameLatencyMonitor?

    func showDemo(_ latency: [String: NetworkMapGameLatencyMetrics]?) {
        isDemo = latency != nil
        latencyByNodeKey = latency ?? [:]
    }

    func update(for snapshot: NetworkMapSnapshot, app: AppState) {
        let lobbies = snapshot.activeGameLobbies
        let sockets = Set(lobbies.map(\.socket))
        if prioritized != (lobbies.count, sockets) {
            prioritized = (lobbies.count, sockets)
            app.p2pService.updateActiveGameLobbies(count: lobbies.count, sockets: sockets)
        }
        guard !app.isInteractiveMockMode, !isDemo else { return }

        let hosts = Dictionary(lobbies.map { lobby in
            (lobby.nodeAddressKey, NetworkMapGameLatencyMonitor.Target(
                network: lobby.network, node: lobby.node, interfaceName: lobby.interfaceName
            ))
        }, uniquingKeysWith: { first, _ in first })
        let targets = hosts.values.sorted { $0.nodeKey < $1.nodeKey }
        guard targets != self.targets else { return }
        self.targets = targets
        if targets.isEmpty { latencyByNodeKey = [:] }

        let monitor = monitor ?? makeMonitor(app: app)
        self.monitor = monitor
        Task { await monitor.updateTargets(targets) }
    }

    private func makeMonitor(app: AppState) -> NetworkMapGameLatencyMonitor {
        NetworkMapGameLatencyMonitor(
            pollInterval: .seconds(3),
            maxWindowSize: 8,
            probe: { [weak app] target in
                guard let app, let network = await Self.network(to: target, app: app) else { return nil }
                return await Self.echoTime(of: target, through: network)
            },
            onUpdate: { [weak self] updated in
                Task { @MainActor [weak self] in
                    guard let self, !self.isDemo else { return }
                    self.latencyByNodeKey = updated
                }
            }
        )
    }

    /// The network that leads to the game's host.
    private static func network(
        to target: NetworkMapGameLatencyMonitor.Target, app: AppState
    ) -> AppleTalkToolTransportSpec? {
        let interface = target.interfaceName.isEmpty ? app.links.defaultInterface : target.interfaceName
        guard !interface.isEmpty else { return nil }
        let network = AppleTalkToolTransportSpec(
            interface: interface, useXPC: app.shouldUseHelper(forInterface: interface)
        )
        // An AURP tunnel has one session with its peer, which belongs to the search for devices.
        if case .aurp = network { return nil }
        return network
    }

    /// Sends one AEP Echo request (`DDP type 4`, SAS socket 4)
    /// and returns the round-trip time in milliseconds, or `nil` when no answer comes.
    private static func echoTime(
        of target: NetworkMapGameLatencyMonitor.Target, through spec: AppleTalkToolTransportSpec
    ) async -> Double? {
        let io = spec.makeDatagramIO(socket: 241, preferredNode: nil)
        // On the links to peers, the socket has a number of its own.
        let clientSocket = (io as? AppleTalkHostSocket)?.number ?? 241
        do {
            try await io.open(interface: spec.interfaceSpec, promiscuous: true)
            let client = AEPPingClient(io: io)
            let config = AEPPingConfiguration(
                count: 1,
                interval: .milliseconds(50),
                timeout: .milliseconds(900),
                payloadSize: 16,
                sourceSocket: clientSocket
            )
            let result = try await client.ping(target: target.echoAddress, configuration: config)
            await io.close()
            return result.replies.first?.roundTripMilliseconds
        } catch {
            await io.close()
            return nil
        }
    }
}
