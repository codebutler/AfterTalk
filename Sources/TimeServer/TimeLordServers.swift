// TimeLordServers.swift
// TimeServer

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
public import AppleTalkCore
import Utilities

/// TimeLord on every network: one ``TimeLordServer`` on each network that `AppleTalkNetworks` finds.
public final class TimeLordServers: Sendable {
    /// What the servers of networks that are gone have done.
    private final class Past: Sendable {
        private struct State {
            var servers: UInt64 = 0
            var requestsServed: UInt64 = 0
            var invalidRequests: UInt64 = 0
            var recentSyncs: [TimeLordSyncRecord] = []
        }

        private let state = Locked(State())

        /// Room for the records of one more server.
        func nextSyncIDs() -> UInt64 {
            state.withLock { state in
                state.servers += 1
                return state.servers << 32
            }
        }

        func add(_ last: TimeLordServerSnapshot) {
            state.withLock { state in
                state.requestsServed &+= last.requestsServed
                state.invalidRequests &+= last.invalidRequests
                state.recentSyncs = Self.newest(state.recentSyncs + last.recentSyncs)
            }
        }

        func snapshot(
            with now: [TimeLordServerSnapshot], networks: [AppleTalkServedNetwork],
            configuration: TimeLordServerConfiguration
        ) -> TimeLordServerSnapshot {
            state.withLock { state in
                TimeLordServerSnapshot(
                    isRunning: !now.isEmpty,
                    serverName: configuration.serverName,
                    networks: networks,
                    timeZoneMode: configuration.timeZoneMode,
                    requestsServed: now.reduce(state.requestsServed) { $0 &+ $1.requestsServed },
                    invalidRequests: now.reduce(state.invalidRequests) { $0 &+ $1.invalidRequests },
                    recentSyncs: Self.newest(state.recentSyncs + now.flatMap(\.recentSyncs)),
                    startedAt: now.compactMap(\.startedAt).min()
                )
            }
        }

        private static func newest(_ records: [TimeLordSyncRecord]) -> [TimeLordSyncRecord] {
            Array(records.sorted { $0.timestamp > $1.timestamp }.prefix(50))
        }
    }

    public let configuration: TimeLordServerConfiguration
    private let service: AppleTalkNetworkService<TimeLordServer>
    private let past = Past()

    /// - Parameter onEvent: Told what happens, and on which interface.
    public init(
        on networks: AppleTalkNetworks,
        configuration: TimeLordServerConfiguration,
        onEvent: (@Sendable (_ interface: String, TimeLordServerEvent) async -> Void)? = nil
    ) {
        var configuration = configuration
        configuration.socket = configuration.socket ?? TimeLordConstants.defaultStandaloneSocket
        self.configuration = configuration
        service = AppleTalkNetworkService(on: networks) { [configuration, past] network in
            let interface = network.interface
            let server = TimeLordServer(
                node: network, interface: interface, configuration: configuration, firstSyncID: past.nextSyncIDs(),
                onEvent: { await onEvent?(interface, $0) }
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

    /// All servers together.
    public func snapshot() async -> TimeLordServerSnapshot {
        var running: [TimeLordServerSnapshot] = []
        var networks: [AppleTalkServedNetwork] = []
        for place in await service.places {
            let snapshot = await place.server?.snapshot()
            if let snapshot { running.append(snapshot) }
            networks.append(AppleTalkServedNetwork(place, address: snapshot?.networks.first?.address))
        }
        return past.snapshot(with: running, networks: networks, configuration: configuration)
    }
}
