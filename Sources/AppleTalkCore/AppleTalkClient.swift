// AppleTalkClient.swift
// AppleTalkCore
//
// Opens an AppleTalk connection for a client, gives it an address, and closes it again.

import Utilities

/// What a client needs to know about the network, and how long it may take to find out.
public struct AppleTalkClientSetup: Sendable {
    /// The zone names to ask the router for (*Inside AppleTalk, 2nd Ed.*, Ch. 8, ZIP `GetZoneList` and
    /// `GetLocalZones`).
    public enum ZoneList: Sendable {
        /// Only this computer's own zone, which the router names in its first answer.
        case own
        /// The zones of the local cable.
        case local
        /// All zones of the internet.
        case all
    }

    public var zones: ZoneList
    /// How long to look for a router.
    public var probeTimeout: Duration
    /// How long to wait for the zone names.
    public var queryTimeout: Duration
    /// The node number to use instead of one found with AARP. Ignored by a transport that finds its own.
    public var node: UInt8?

    public init(
        zones: ZoneList = .own,
        probeTimeout: Duration = .milliseconds(350),
        queryTimeout: Duration = .milliseconds(1200),
        node: UInt8? = nil
    ) {
        self.zones = zones
        self.probeTimeout = probeTimeout
        self.queryTimeout = queryTimeout
        self.node = node
    }
}

/// An open AppleTalk connection of a client, with this computer's address on it.
///
/// Use ``withAppleTalkClient(_:interface:openSpec:replySocket:setup:isolation:_:)`` to do one thing and
/// close. ``open(_:interface:openSpec:replySocket:setup:)`` is for connections that stay open, which the
/// caller has to close.
public struct AppleTalkClient: Sendable {
    public let io: any AppleTalkDatagramIO
    /// The interface name, as shown to people.
    public let interface: String
    /// This computer's address, with the socket at which replies arrive. A shared node gets another one when
    /// a router gives its network a number.
    public var address: AppleTalkAddress { (io as? any AppleTalkBoundSocketIO)?.boundAddress ?? openedAddress }
    private let openedAddress: AppleTalkAddress
    /// The router and zones that were found.
    public let discovery: AppleTalkZoneDiscoveryResult

    public init(
        io: any AppleTalkDatagramIO, interface: String, address: AppleTalkAddress,
        discovery: AppleTalkZoneDiscoveryResult = .noRouter
    ) {
        self.io = io
        self.interface = interface
        openedAddress = address
        self.discovery = discovery
    }

    /// The socket to send from and to receive replies at.
    public var socket: UInt8 { address.socket }
    /// The socket for another connection over the same `io`: `preferred`, or ``socket`` where `io` has only
    /// that one. The macOS helper, for example, sends everything from the socket it was opened with.
    public func anotherSocket(_ preferred: UInt8) -> UInt8 { io.isSingleSocketBound ? socket : preferred }
    public var router: AppleTalkRouterInfo? { discovery.router }

    /// Opens `io` and finds an address and the router, as a node does when it starts (*Inside AppleTalk,
    /// 2nd Ed.*, Ch. 2 pp. 2-12 to 2-16 and Ch. 8 p. 8-9). Closes `io` when that fails.
    ///
    /// - Parameters:
    ///   - io: A connection that is not open yet.
    ///   - openSpec: What to pass to `io.open`, when that differs from `interface`.
    public static func open(
        _ io: any AppleTalkDatagramIO,
        interface: String,
        openSpec: String? = nil,
        replySocket: UInt8,
        setup: AppleTalkClientSetup = AppleTalkClientSetup()
    ) async throws -> AppleTalkClient {
        do {
            try await io.open(interface: openSpec ?? interface, promiscuous: true)
            var (address, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: openSpec ?? interface,
                io: io,
                replySocket: replySocket,
                fetchZoneList: setup.zones != .own,
                localOnlyZones: setup.zones == .local,
                probeTimeout: setup.probeTimeout,
                queryTimeout: setup.queryTimeout
            )
            if let node = setup.node, !(io is any AppleTalkSelfAddressingIO) {
                try await io.setLocalAddress(network: address.network, node: node)
                address = AppleTalkAddress(network: address.network, node: node, socket: 0)
            }
            // The macOS helper can bind another socket than the one asked for. The others report 0.
            let socket = address.socket == 0 ? replySocket : address.socket
            return AppleTalkClient(
                io: io,
                interface: interface,
                address: AppleTalkAddress(network: address.network, node: address.node, socket: socket),
                discovery: discovery
            )
        } catch {
            await io.close()
            throw error
        }
    }

    /// Binds a socket of its own on the node of `network`, and finds the router.
    public static func open(on network: AppleTalkNetwork) async throws -> AppleTalkClient {
        let socket = try await network.bindSocket(nil)
        do {
            let found = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: network.interface, io: socket, replySocket: socket.boundAddress.socket,
                fetchZoneList: false, probeTimeout: AppleTalkClientSetup().probeTimeout
            )
            return AppleTalkClient(
                io: socket, interface: network.interface, address: socket.boundAddress, discovery: found.discovery
            )
        } catch {
            await socket.close()
            throw error
        }
    }

    /// Looks for names with NBP, through the router if there is one (*Inside AppleTalk, 2nd Ed.*, Ch. 7).
    public func lookUp(
        object: String = "=",
        type: String,
        zone: String = "*",
        timeout: Duration = .seconds(3),
        retryInterval: Duration = .seconds(1)
    ) async throws -> [NBPTuple] {
        try await AppleTalkZoneDiscovery.nbpLookup(
            io: io,
            localAddress: address,
            replySocket: socket,
            router: router,
            object: object,
            type: type,
            zone: zone,
            timeout: timeout,
            retryInterval: retryInterval
        )
    }
}

/// Opens `io`, runs `body`, and has closed `io` when it returns or throws.
///
/// A connection closed in a task of its own can outlive the command that opened it, and then the next one
/// can't open the same socket.
public func withAppleTalkClient<Result>(
    _ io: any AppleTalkDatagramIO,
    interface: String,
    openSpec: String? = nil,
    replySocket: UInt8,
    setup: AppleTalkClientSetup = AppleTalkClientSetup(),
    isolation: isolated (any Actor)? = #isolation,
    _ body: (AppleTalkClient) async throws -> Result
) async throws -> Result {
    let client = try await AppleTalkClient.open(
        io,
        interface: interface,
        openSpec: openSpec,
        replySocket: replySocket,
        setup: setup
    )
    return try await withCleanup({ await io.close() }) {
        try await body(client)
    }
}

/// Runs `body` with a client on each of `networks` that works.
///
/// - Throws: What `body` throws, or why the one network that the user chose can't be used.
public func withAppleTalkClients<Result>(
    on networks: AppleTalkNetworks,
    isolation: isolated (any Actor)? = #isolation,
    _ body: ([AppleTalkClient]) async throws -> Result
) async throws -> Result {
    let service = AppleTalkNetworkService(on: networks) {
        try await AppleTalkClient.open(on: $0)
    } stop: {
        await $0.io.close()
    }
    try await service.start()
    // Else what is asked on all of them would find everything twice on a network with two connections.
    await service.waitUntilCompared()
    do {
        let result = try await body(await service.serversByNetwork)
        await service.stop()
        return result
    } catch {
        await service.stop()
        throw error
    }
}
