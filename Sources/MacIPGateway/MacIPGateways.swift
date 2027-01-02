// MacIPGateways.swift
// MacIPGateway

#if !os(WASI)
import Foundation
import Logging
public import AppleTalkCore
import Utilities

/// MacIP on every network: one ``MacIPGateway`` on each network that `AppleTalkNetworks` finds.
///
/// When the Macs share this computer's connection, each gateway gives out addresses of the same subnet to its
/// own Macs and has an uplink of its own. So two Macs on two networks can have the same IP address, and don't
/// notice: they reach each other through AppleTalk, not through a gateway.
///
/// When the Macs are connected directly to the local network (``MacIPGatewayConfiguration/direct``), the gateways
/// share one ``DirectNetwork``, and every Mac has an address of its own.
public final class MacIPGateways: Sendable {
    /// One network's gateway. It is replaced when this computer moves to another local network, because the
    /// addresses that it tells Macs change.
    private actor Seat {
        private let make: @Sendable (MacIPGatewayConfiguration) -> MacIPGateway
        private let past: Past
        private var gateway: MacIPGateway?
        private var isStopped = false

        init(past: Past, make: @escaping @Sendable (MacIPGatewayConfiguration) -> MacIPGateway) {
            self.past = past
            self.make = make
        }

        func run(_ configuration: MacIPGatewayConfiguration) async throws {
            await end()
            let new = make(configuration)
            gateway = new
            do {
                _ = try await new.start()
            } catch {
                if gateway === new { gateway = nil }
                throw error
            }
            if isStopped { await new.stop() }
        }

        private func end() async {
            guard let old = gateway else { return }
            gateway = nil
            past.add(await old.snapshot())
            await old.stop()
        }

        func stop() async {
            isStopped = true
            await end()
        }

        func snapshot() async -> MacIPGatewaySnapshot? { await gateway?.snapshot() }
    }

    /// What the gateways of networks that are gone have carried.
    private final class Past: Sendable {
        private struct State {
            var packets: (rx: UInt64, tx: UInt64) = (0, 0)
            var bytes: (rx: UInt64, tx: UInt64) = (0, 0)
        }

        private let state = Locked(State())

        func add(_ last: MacIPGatewaySnapshot) {
            state.withLock { state in
                state.packets = (state.packets.rx &+ last.totalPacketsRx, state.packets.tx &+ last.totalPacketsTx)
                state.bytes = (state.bytes.rx &+ last.totalBytesRx, state.bytes.tx &+ last.totalBytesTx)
            }
        }

        func snapshot(
            with now: [MacIPGatewaySnapshot], networks: [AppleTalkServedNetwork],
            configuration: MacIPGatewayConfiguration, directInterface: String?, problem: String?
        ) -> MacIPGatewaySnapshot {
            state.withLock { state in
                MacIPGatewaySnapshot(
                    isRunning: !now.isEmpty,
                    gatewayName: configuration.gatewayName,
                    networks: networks,
                    subnet: configuration.subnet,
                    gatewayIP: configuration.gatewayIP,
                    dnsServer: now.first?.dnsServer ?? configuration.dnsServer,
                    leases: now.flatMap(\.leases),
                    activeTCPConnections: now.reduce(0) { $0 + $1.activeTCPConnections },
                    activeUDPFlows: now.reduce(0) { $0 + $1.activeUDPFlows },
                    totalPacketsRx: now.reduce(state.packets.rx) { $0 &+ $1.totalPacketsRx },
                    totalPacketsTx: now.reduce(state.packets.tx) { $0 &+ $1.totalPacketsTx },
                    totalBytesRx: now.reduce(state.bytes.rx) { $0 &+ $1.totalBytesRx },
                    totalBytesTx: now.reduce(state.bytes.tx) { $0 &+ $1.totalBytesTx },
                    startedAt: now.compactMap(\.startedAt).min(),
                    directInterface: directInterface,
                    problem: problem
                )
            }
        }
    }

    /// The configuration with the addresses of the local network that this computer is in now.
    private final class Current: Sendable {
        private let value: Locked<MacIPGatewayConfiguration>

        init(_ value: MacIPGatewayConfiguration) { self.value = Locked(value) }

        var configuration: MacIPGatewayConfiguration { value.withLock { $0 } }

        func move(to host: LANHost) {
            value.withLock { value in
                value.subnet = host.subnet
                value.gatewayIP = host.address
                value.poolRange = value.direct?.range ?? host.subnet.defaultDynamicPool
                if value.direct?.usesNetworkDNS == true { value.dnsServer = host.dnsServer }
            }
        }
    }

    /// As given to the initializer. The snapshot has the addresses in use.
    public let configuration: MacIPGatewayConfiguration
    private let service: AppleTalkNetworkService<Seat>
    private let past = Past()
    private let current: Current
    private let direct: DirectNetwork?

    /// - Parameters:
    ///   - openPort: Opens the interface of the local network, when Macs are connected directly to it. By default
    ///     this process does that itself, which takes the rights of an administrator.
    ///   - onEvent: Told what happens, and on which interface.
    public init(
        on networks: AppleTalkNetworks,
        configuration: MacIPGatewayConfiguration,
        openPort: LANPortOpener? = nil,
        onEvent: (@Sendable (_ interface: String, MacIPGatewayEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        let openPort = openPort ?? { try LocalLANPort(interface: $0) }
        let current = Current(configuration)
        let direct = configuration.direct.map {
            DirectNetwork(settings: $0, idleLifetime: .seconds(configuration.leaseDuration), openPort: openPort)
        }
        self.current = current
        self.direct = direct
        service = AppleTalkNetworkService(on: networks) { [past] network in
            let interface = network.interface
            let seat = Seat(past: past) { configuration in
                guard let direct else {
                    return MacIPGateway(
                        node: network, interfaceName: interface, configuration: configuration,
                        onEvent: { await onEvent?(interface, $0) }
                    )
                }
                return MacIPGateway(
                    node: network, interfaceName: interface, configuration: configuration,
                    onEvent: { await onEvent?(interface, $0) },
                    uplink: {
                        DirectUplink(network: direct, interface: interface, configuration: configuration, send: $0)
                    }
                )
            }
            try await seat.run(current.configuration)
            return seat
        } stop: { seat in
            await seat.stop()
        }
    }

    /// Starts on all networks. See `AppleTalkNetworkService.start()` for when this fails. When Macs are to be
    /// connected directly to the local network, it also fails if that can't be reached.
    public func start() async throws {
        guard let direct else { return try await service.start() }
        do {
            let host = try await direct.start { [weak self] host in await self?.move(to: host) }
            current.move(to: host)
            try await service.start()
        } catch {
            await direct.stop()
            throw error
        }
    }

    private func move(to host: LANHost) async {
        directLogger.info("This computer is now \(host.address) in \(host.subnet)")
        current.move(to: host)
        for place in await service.places {
            do {
                try await place.server?.run(current.configuration)
            } catch {
                directLogger.warning("MacIP did not start again on \(place.interface): \(error)")
            }
        }
    }

    /// Stops on all networks, for good.
    public func stop() async {
        await service.stop()
        await direct?.stop()
    }

    /// All gateways together.
    public func snapshot() async -> MacIPGatewaySnapshot {
        var running: [MacIPGatewaySnapshot] = []
        var networks: [AppleTalkServedNetwork] = []
        for place in await service.places {
            let snapshot = await place.server?.snapshot()
            if let snapshot { running.append(snapshot) }
            networks.append(AppleTalkServedNetwork(place, address: snapshot?.networks.first?.address))
        }
        let problem = running.isEmpty ? nil : await direct?.problem
        return past.snapshot(
            with: running, networks: networks, configuration: current.configuration,
            directInterface: running.isEmpty ? nil : await direct?.host?.interface, problem: problem
        )
    }
}
#endif
