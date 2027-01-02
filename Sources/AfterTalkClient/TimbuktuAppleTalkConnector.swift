// TimbuktuAppleTalkConnector.swift
// AfterTalkClient
//
// Finds Timbuktu hosts and opens connections to them over any AppleTalk network. `aft timbuktu`, the
// desktop app and the MCP tools all use this.

#if !os(WASI)

public import AFPSession
public import AppleTalkCore
import Foundation
public import Shared
public import TimbuktuProtocol
import Utilities

/// Timbuktu over AppleTalk: name lookup (*Inside AppleTalk, 2nd Ed.*, Ch. 7) and the ATP and ADSP
/// connection (`docs/reverse-engineering/11-timbuktu.md`).
public struct TimbuktuAppleTalkConnector: Sendable {
    /// A connection to one host. The caller runs `close` when it is done.
    public typealias Connection = (provider: any TimbuktuTransportProvider, close: @Sendable () async -> Void)

    private let transport: NetworkTransport
    private let mode: RuntimeMode
    private let receiveInterface: String?
    private let interfaceName: String?

    /// - Parameters:
    ///   - transport: The AppleTalk network.
    ///   - mode: Whether the macOS helper opens Ethernet interfaces.
    ///   - interfaceName: The name of the network in the hosts that are found, when it is not the usual one.
    public init(
        transport: NetworkTransport, mode: RuntimeMode, receiveInterface: String? = nil, interfaceName: String? = nil
    ) {
        self.transport = transport
        self.mode = mode
        self.receiveInterface = receiveInterface
        self.interfaceName = interfaceName
    }

    /// Looks for hosts.
    ///
    /// - Parameter zone: One zone, or `"*"` for all zones that the router lists (Ch. 8, `GetZoneList`).
    public func discoverHosts(zone: String, timeout: Duration) async throws -> [TimbuktuEndpoint] {
        let searchesAllZones = zone.isEmpty || zone == "*"
        return try await withLookupClient(allZones: searchesAllZones) { client in
            try await TimbuktuClient.discoverHosts(
                io: client.io,
                localAddress: client.address,
                replySocket: client.socket,
                router: client.router,
                zones: client.discovery.zones,
                targetZone: searchesAllZones ? nil : zone,
                interface: interfaceName ?? transport.appleTalkInterface ?? client.interface,
                timeout: timeout
            )
        }
    }

    private func withLookupClient<T: Sendable>(
        allZones: Bool, _ body: (AppleTalkClient) async throws -> T
    ) async throws -> T {
        try await withAppleTalkClient(
            transport: transport,
            mode: mode,
            replySocket: Self.randomSocket(),
            receiveInterface: receiveInterface,
            setup: AppleTalkClientSetup(zones: allZones ? .all : .own),
            body
        )
    }

    /// The address of `host`, which is an address (`net.node.socket`) or a name to look up.
    ///
    /// - Returns: `nil` when no host has that name. Of several, the one in this computer's own zone.
    public func address(of host: String, zone: String = "*", timeout: Duration) async throws -> AppleTalkAddress? {
        if let address = try? AddressParser.parseAddress(host) { return address }
        let searchesAllZones = zone.isEmpty || zone == "*"
        return try await withLookupClient(allZones: searchesAllZones) { client in
            try await AppleTalkZoneDiscovery.findHost(
                named: host,
                types: TimbuktuConstants.discoveryNBPTypes,
                io: client.io,
                localAddress: client.address,
                replySocket: client.socket,
                router: client.router,
                zones: client.discovery.zones, ownZone: client.discovery.myZone,
                targetZone: searchesAllZones ? nil : zone,
                timeout: timeout
            )?.address
        }
    }

    /// Opens the network for a connection to the host at `address`.
    public func connect(to address: AppleTalkAddress) async throws -> Connection {
        // A node of its own, where this program may open the interface itself: ATP and ADSP then get
        // separate sockets on one address.
        if let interface = (transport.link as? EtherTalkLink)?.interface, mode == .standalone {
            let device = try await PlatformFactory.createRawEthernetDeviceAsync(
                interface: interface, promiscuous: true, enableSNAPFilter: true
            )
            do {
                let node = AppleTalkNode(device: device, mac: try PlatformFactory.macAddress(for: interface))
                do {
                    _ = try await node.start()
                } catch {
                    node.close()
                    throw error
                }
                return (TimbuktuAppleTalkTransportProvider(node: node, hostAddress: address), {
                    node.close()
                    device.close()
                })
            } catch {
                device.close()
                throw error
            }
        }

        // With the router, which passes on what goes to other networks.
        let client = try await AppleTalkDatagramOpener.openClient(
            transport: transport, mode: mode, replySocket: Self.randomSocket(), receiveInterface: receiveInterface
        )
        return (
            TimbuktuAppleTalkIOTransportProvider(io: client.io, localSocket: client.socket, hostAddress: address),
            { await client.io.close() }
        )
    }

    /// A dynamic socket number (Ch. 4 p. 4-7: 128 to 254).
    private static func randomSocket() -> UInt8 { .random(in: 140...240) }
}

#endif
