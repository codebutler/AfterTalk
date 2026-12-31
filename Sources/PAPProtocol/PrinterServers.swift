// PrinterServers.swift
// PAPProtocol

public import AppleTalkCore

/// The virtual printers on every network: one ``PAPMultiPrinterServer`` on each network that
/// `AppleTalkNetworks` finds.
public final class PrinterServers: Sendable {
    /// Where the printers run now.
    public struct Snapshot: Sendable, Equatable {
        /// The networks, with the address of the node that has the printers.
        public var networks: [AppleTalkServedNetwork] = []
        /// Every printer on every network.
        public var printers: [PAPBoundPrinter] = []

        public init(networks: [AppleTalkServedNetwork] = [], printers: [PAPBoundPrinter] = []) {
            self.networks = networks
            self.printers = printers
        }
    }

    private let service: AppleTalkNetworkService<PAPMultiPrinterServer>

    /// - Parameter onEvent: Told on which networks the printers start and stop.
    public init(
        on networks: AppleTalkNetworks,
        configurations: [PAPServerConfiguration],
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil,
        onEvent: @escaping @Sendable (AppleTalkNetworkEvent<PAPMultiPrinterServer>) async -> Void = { _ in }
    ) {
        service = AppleTalkNetworkService(on: networks) { network in
            let server = PAPMultiPrinterServer(
                source: network.printerSockets, interface: network.interface, configurations: configurations,
                onJobReceived: onJobReceived
            )
            try await server.start()
            return server
        } stop: { server in
            await server.stop()
        } onEvent: { event in
            await onEvent(event)
        }
    }

    /// Starts on all networks. See `AppleTalkNetworkService.start()` for when this fails.
    public func start() async throws { try await service.start() }

    /// Stops on all networks, for good.
    public func stop() async { await service.stop() }

    public func snapshot() async -> Snapshot {
        var snapshot = Snapshot()
        for place in await service.places {
            let printers = await place.server?.listeningPrinters ?? []
            snapshot.printers += printers
            snapshot.networks.append(AppleTalkServedNetwork(place, address: printers.first.map {
                AppleTalkAddress(network: $0.address.network, node: $0.address.node, socket: 0)
            }))
        }
        return snapshot
    }
}
