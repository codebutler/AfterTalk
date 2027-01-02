// DirectUplink.swift
// MacIPGateway

#if !os(WASI)
import AppleTalkCore
import Foundation
import Utilities

/// One gateway's connection to the local network, where its Macs have addresses of their own.
///
/// This computer can't send packets to its own hardware address and get them back. So what Macs send to its IP
/// address goes through a ``UserspaceNATEngine``, which reaches the services of AfterTalk. In the other
/// direction this computer can't open connections to the Macs; other computers can.
final class DirectUplink: MacIPUplink, MacIPAddressSource, Sendable {
    private let network: DirectNetwork
    private let interface: String
    private let hostAddress: IPv4Address
    private let toMac: @Sendable (Data) async -> Void
    private let services: UserspaceNATEngine

    private let attachment = Locked<(id: Int, delivery: Task<Void, Never>)?>(nil)

    init(
        network: DirectNetwork, interface: String, configuration: MacIPGatewayConfiguration,
        send: @escaping @Sendable (Data) async -> Void
    ) {
        self.network = network
        self.interface = interface
        hostAddress = configuration.gatewayIP
        toMac = send
        services = UserspaceNATEngine(
            gatewayIP: configuration.gatewayIP,
            // Asked for each time, because it may change.
            dnsServer: configuration.direct?.usesNetworkDNS == true ? nil : configuration.dnsServer,
            maxTCPMSS: MacIPMTU.clampedTCPMSS,
            enableICMPProxy: configuration.enableICMPProxy, hostServices: configuration.hostServices, emitIPv4: send
        )
    }

    private var id: Int? { attachment.withLock { $0?.id } }

    private func client(_ address: AppleTalkAddress) -> DirectClient? { id.map { DirectClient(address, uplink: $0) } }

    // MARK: MacIPUplink

    var addresses: (any MacIPAddressSource)? { self }

    func start() async { await services.start() }

    func stop() async {
        let old = attachment.withLock { attachment in
            defer { attachment = nil }
            return attachment
        }
        if let old { await network.detach(old.id) }
        await services.stop()
    }

    func handleInboundPacket(_ packet: IPv4Packet) async {
        if packet.destination == hostAddress {
            await services.handleInboundPacket(packet)
        } else {
            await network.send(packet)
        }
    }

    func snapshot() async -> NATStatsSnapshot { await services.snapshot() }

    // MARK: MacIPAddressSource

    func begin(isInUse: @escaping MacIPAddressCheck) async {
        let new = await network.attach(interface: interface, isInUse: isInUse, send: toMac)
        attachment.withLock { $0 = new }
    }

    var dnsServer: IPv4Address? {
        get async {
            if let learned = await network.learnedDNS { return learned }
            return await network.host?.dnsServer
        }
    }

    func assign(to client: AppleTalkAddress) async -> IPv4Address? {
        guard let client = self.client(client) else { return nil }
        return await network.assign(to: client)
    }

    func claim(_ address: IPv4Address, for client: AppleTalkAddress) async -> Bool {
        guard let client = self.client(client) else { return false }
        return await network.claim(address, for: client)
    }

    func move(_ address: IPv4Address, to client: AppleTalkAddress) async {
        guard let client = self.client(client) else { return }
        await network.move(address, to: client)
    }

    func release(_ address: IPv4Address, from client: AppleTalkAddress) async {
        guard isHeld(address, by: client) else { return }
        await network.giveBack(address)
    }

    func isHeld(_ address: IPv4Address) -> Bool {
        guard let holding = network.table.holding(of: address) else { return false }
        return holding.client.uplink == id
    }

    func isHeld(_ address: IPv4Address, by client: AppleTalkAddress) -> Bool {
        guard let client = self.client(client) else { return false }
        return network.table.holding(of: address)?.client == client
    }

    func answersLookup(for address: IPv4Address, from client: AppleTalkAddress) -> Bool {
        guard let client = self.client(client) else { return false }
        return network.answersLookup(for: address, from: client)
    }

    func maintain() async {
        if let id { await network.maintain(uplink: id) }
    }
}
#endif
