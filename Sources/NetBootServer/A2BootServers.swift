// A2BootServers.swift
// NetBootServer

#if !os(WASI)
import Foundation
public import AppleTalkCore
import Utilities

/// `a2boot` on every network: one ``A2BootServer`` on each network that `AppleTalkNetworks` finds.
///
/// A starting Apple II looks for its boot blocks with an NBP lookup in its own zone (*Inside AppleTalk,
/// 2nd Ed.*, Ch. 7 p. 7-17), so it finds the server of its own network.
public final class A2BootServers: Sendable {
    /// What the servers of networks that are gone have done.
    private final class Past: Sendable {
        private struct State {
            var servers: UInt64 = 0
            var blocksServed: UInt64 = 0
            var bytesServed: UInt64 = 0
            var completedBoots: UInt64 = 0
            var invalidRequests: UInt64 = 0
            var recentActivity: [A2BootActivityRecord] = []
        }

        private let state = Locked(State())

        /// Room for the records of one more server.
        func nextActivityIDs() -> UInt64 {
            state.withLock { state in
                state.servers += 1
                return state.servers << 32
            }
        }

        func add(_ last: A2BootServerSnapshot) {
            state.withLock { state in
                state.blocksServed &+= last.blocksServed
                state.bytesServed &+= last.bytesServed
                state.completedBoots &+= last.completedBoots
                state.invalidRequests &+= last.invalidRequests
                state.recentActivity = Self.newest(state.recentActivity + last.recentActivity)
            }
        }

        func snapshot(
            with now: [A2BootServerSnapshot], networks: [AppleTalkServedNetwork], store: A2BootBlockStore,
            configuration: A2BootConfiguration, afpRunning: Bool, afpConnectedClients: Int
        ) -> A2BootServerSnapshot {
            state.withLock { state in
                A2BootServerSnapshot(
                    isRunning: !now.isEmpty,
                    serverName: configuration.serverName,
                    zone: configuration.zone.isEmpty ? "*" : configuration.zone,
                    networks: networks,
                    registeredNBPTypes: store.registeredNBPTypes,
                    bootFiles: store.metadata,
                    blocksServed: now.reduce(state.blocksServed) { $0 &+ $1.blocksServed },
                    bytesServed: now.reduce(state.bytesServed) { $0 &+ $1.bytesServed },
                    completedBoots: now.reduce(state.completedBoots) { $0 &+ $1.completedBoots },
                    invalidRequests: now.reduce(state.invalidRequests) { $0 &+ $1.invalidRequests },
                    afpRunning: afpRunning,
                    afpConnectedClients: afpConnectedClients,
                    recentActivity: Self.newest(state.recentActivity + now.flatMap(\.recentActivity))
                )
            }
        }

        private static func newest(_ records: [A2BootActivityRecord]) -> [A2BootActivityRecord] {
            Array(records.sorted { $0.timestamp > $1.timestamp }.prefix(50))
        }
    }

    /// The boot files that every server answers with.
    private final class Files: Sendable {
        private let stored: Locked<A2BootBlockStore>

        init(_ store: A2BootBlockStore) { stored = Locked(store) }

        var store: A2BootBlockStore {
            get { stored.withLock { $0 } }
            set { stored.withLock { $0 = newValue } }
        }
    }

    public let configuration: A2BootConfiguration
    private let service: AppleTalkNetworkService<A2BootServer>
    private let past = Past()
    private let files: Files

    /// - Parameter onEvent: Told what happens on any network.
    public init(
        on networks: AppleTalkNetworks,
        configuration: A2BootConfiguration,
        onEvent: (@Sendable (A2BootServerEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        let files = Files(configuration.loadBootFiles())
        self.files = files
        service = AppleTalkNetworkService(on: networks) { [past] network in
            let server = A2BootServer(
                node: network, interface: network.interface, configuration: configuration,
                preloadedStore: files.store, firstActivityID: past.nextActivityIDs(), onEvent: onEvent
            )
            try await server.start()
            return server
        } stop: { [past] server in
            past.add(await server.snapshot())
            await server.stop()
        }
    }

    /// Starts on all networks. See `AppleTalkNetworkService.start()` for when this fails.
    public func start() async throws { try await service.start() }

    /// Stops on all networks, for good.
    public func stop() async { await service.stop() }

    /// Reads the boot files again and updates the registered names on all networks.
    public func reloadBootFiles() async {
        files.store = configuration.loadBootFiles()
        for server in await service.servers { await server.reloadBootFiles() }
    }

    /// All servers together.
    public func snapshot(afpRunning: Bool = false, afpConnectedClients: Int = 0) async -> A2BootServerSnapshot {
        var running: [A2BootServerSnapshot] = []
        var networks: [AppleTalkServedNetwork] = []
        for place in await service.places {
            let snapshot = await place.server?.snapshot()
            if let snapshot { running.append(snapshot) }
            networks.append(AppleTalkServedNetwork(place, address: snapshot?.networks.first?.address))
        }
        return past.snapshot(
            with: running, networks: networks, store: files.store, configuration: configuration,
            afpRunning: afpRunning, afpConnectedClients: afpConnectedClients
        )
    }
}
#endif
