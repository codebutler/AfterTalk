// MacIPGateways.swift
// MacIPGateway

#if !os(WASI)
import Foundation
public import AppleTalkCore
import Utilities

/// MacIP on every network: one ``MacIPGateway`` on each network that `AppleTalkNetworks` finds.
///
/// Each gateway gives out addresses of the same subnet to its own Macs and has an uplink of its own. So
/// two Macs on two networks can have the same IP address, and don't notice: they reach each other through
/// AppleTalk, not through a gateway.
public final class MacIPGateways: Sendable {
    /// What the gateways of networks that are gone have carried.
    private final class Past: @unchecked Sendable {
        private let lock = PlatformLock()
        private var packets: (rx: UInt64, tx: UInt64) = (0, 0)
        private var bytes: (rx: UInt64, tx: UInt64) = (0, 0)

        func add(_ last: MacIPGatewaySnapshot) {
            lock.withLock {
                packets = (packets.rx &+ last.totalPacketsRx, packets.tx &+ last.totalPacketsTx)
                bytes = (bytes.rx &+ last.totalBytesRx, bytes.tx &+ last.totalBytesTx)
            }
        }

        func snapshot(
            with now: [MacIPGatewaySnapshot], networks: [AppleTalkServedNetwork], configuration: MacIPGatewayConfiguration
        ) -> MacIPGatewaySnapshot {
            lock.withLock {
                MacIPGatewaySnapshot(
                    isRunning: !now.isEmpty,
                    gatewayName: configuration.gatewayName,
                    networks: networks,
                    subnet: configuration.subnet,
                    gatewayIP: configuration.gatewayIP,
                    dnsServer: configuration.dnsServer,
                    leases: now.flatMap(\.leases),
                    activeTCPConnections: now.reduce(0) { $0 + $1.activeTCPConnections },
                    activeUDPFlows: now.reduce(0) { $0 + $1.activeUDPFlows },
                    totalPacketsRx: now.reduce(packets.rx) { $0 &+ $1.totalPacketsRx },
                    totalPacketsTx: now.reduce(packets.tx) { $0 &+ $1.totalPacketsTx },
                    totalBytesRx: now.reduce(bytes.rx) { $0 &+ $1.totalBytesRx },
                    totalBytesTx: now.reduce(bytes.tx) { $0 &+ $1.totalBytesTx },
                    startedAt: now.compactMap(\.startedAt).min()
                )
            }
        }
    }

    public let configuration: MacIPGatewayConfiguration
    private let service: AppleTalkNetworkService<MacIPGateway>
    private let past = Past()

    /// - Parameter onEvent: Told what happens, and on which interface.
    public init(
        on networks: AppleTalkNetworks,
        configuration: MacIPGatewayConfiguration,
        onEvent: @escaping @Sendable (_ interface: String, MacIPGatewayEvent) async -> Void = { _, _ in }
    ) {
        self.configuration = configuration
        service = AppleTalkNetworkService(on: networks) { network in
            let interface = network.interface
            let gateway = MacIPGateway(
                node: network, interfaceName: interface, configuration: configuration,
                onEvent: { await onEvent(interface, $0) }
            )
            _ = try await gateway.start()
            return gateway
        } stop: { [past] gateway in
            past.add(await gateway.snapshot())
            await gateway.stop()
        }
    }

    /// Starts on all networks. See `AppleTalkNetworkService.start()` for when this fails.
    public func start() async throws { try await service.start() }

    /// Stops on all networks, for good.
    public func stop() async { await service.stop() }

    /// All gateways together.
    public func snapshot() async -> MacIPGatewaySnapshot {
        var running: [MacIPGatewaySnapshot] = []
        var networks: [AppleTalkServedNetwork] = []
        for place in await service.places {
            let snapshot = await place.server?.snapshot()
            if let snapshot { running.append(snapshot) }
            networks.append(AppleTalkServedNetwork(place, address: snapshot?.networks.first?.address))
        }
        return past.snapshot(with: running, networks: networks, configuration: configuration)
    }
}
#endif
