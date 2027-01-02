// AppleTalkNetwork.swift
// AppleTalkCore
//
// One network that this computer is on, for the servers of ``AppleTalkNetworks``.
//
// - Inside AppleTalk, Second Edition (1990), Chapter 4: Datagram Delivery Protocol (nodes and sockets)
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (lookups, pp. 7-7 to 7-12)

import Utilities

/// This computer's node on one network. All servers take their sockets from it, so that they share one
/// address and one connection to the network.
///
/// The macOS helper has only one socket for each connection to it. There, every socket gets a connection
/// and thereby a node of its own (``init(interface:openingEachSocket:)``).
public final class AppleTalkNetwork: AppleTalkSocketSource, Sendable {
    /// The name of the interface, such as `"en0"` or `"ltoudp://239.192.76.84:1954"`.
    public let interface: String

    private enum Connection {
        case shared(AppleTalkSocketHost)
        case perSocket(@Sendable (_ socket: UInt8) throws -> any AppleTalkDatagramIO)
    }

    private let connection: Connection
    /// What to pass to `io.open`, when that differs from ``interface``.
    private let openSpec: String

    private struct State {
        var hiddenNames = AppleTalkHiddenNames.nothing
        var isStopped = false
        /// Nodes of single sockets, and whether each has started.
        var hosts: [(host: AppleTalkSocketHost, hasStarted: Bool)] = []
        var numbers = DynamicSocketNumbers()
        /// A socket for this class itself. It is open as long as the network is.
        var ownSocket: (any AppleTalkServerSocket)?
        var mark: NBPName?
    }

    private let state = Locked(State())

    /// A network that `io` connects to. Nothing else may read from it.
    public init(interface: String, openSpec: String? = nil, io: any AppleTalkDatagramIO) {
        self.interface = interface
        self.openSpec = openSpec ?? interface
        connection = .shared(AppleTalkSocketHost(io: io, interface: openSpec ?? interface))
    }

    /// A network that needs a connection for each socket.
    public init(
        interface: String, openSpec: String? = nil,
        openingEachSocket makeIO: @escaping @Sendable (_ socket: UInt8) throws -> any AppleTalkDatagramIO
    ) {
        self.interface = interface
        self.openSpec = openSpec ?? interface
        connection = .perSocket(makeIO)
    }

    /// The address of the node, or of the first one if each socket has its own. `nil` when the network is
    /// not open.
    public var address: AppleTalkAddress? {
        guard let socket = state.withLock({ $0.ownSocket }), !Self.isClosed(socket) else { return nil }
        let address = socket.boundAddress
        return AppleTalkAddress(network: address.network, node: address.node, socket: 0)
    }

    /// The node that all servers share, if there is one.
    public var sharedHost: AppleTalkSocketHost? {
        if case .shared(let host) = connection { host } else { nil }
    }

    // MARK: - Start and stop

    /// Connects to the network. After an error there is nothing to stop.
    ///
    /// - Parameter mark: See ``networksInReach()``.
    func start(mark: NBPName) async throws {
        state.withLock { $0.mark = mark }
        do {
            if case .shared(let host) = connection {
                host.mark = mark
                try await host.start()
            }
            let socket = try await bindSocket(nil)
            sharedHost?.isOnlyForProbes(socket.boundAddress.socket)
            state.withLock { $0.ownSocket = socket }
        } catch {
            await stop()
            throw error
        }
    }

    /// Closes all sockets and leaves the network.
    func stop() async {
        let open = state.withLock { state in
            state.isStopped = true
            state.ownSocket = nil
            defer { state.hosts = [] }
            return state.hosts
        }
        for (host, _) in open { await host.stop() }
        if case .shared(let host) = connection { await host.stop() }
    }

    /// Whether the connection ended, for example because its device is gone.
    var isClosed: Bool { address == nil }

    private static func isClosed(_ socket: any AppleTalkServerSocket) -> Bool {
        (socket as? AppleTalkHostSocket)?.isClosed ?? false
    }

    // MARK: - Sockets

    /// Whether a server has to do with the one socket it binds. Other servers can bind one all the same.
    public var hasSingleSocket: Bool {
        switch connection {
        case .shared(let host): host.hasSingleSocket
        case .perSocket: true
        }
    }

    public func bindSocket(_ number: UInt8?) async throws -> any AppleTalkServerSocket {
        switch connection {
        case .shared(let host):
            return try host.openSocket(number)
        case .perSocket(let makeIO):
            let number = number ?? state.withLock { state in state.numbers.take { _ in true } }
                ?? AppleTalkNode.dynamicSockets.lowerBound
            let host = AppleTalkSocketHost(io: try makeIO(number), interface: openSpec, options: Self.oneSocket)
            let isOpen = state.withLock { state in
                guard !state.isStopped else { return false }
                state.hosts.removeAll { $0.hasStarted && $0.host.address == nil }
                state.hosts.append((host, false))
                host.hidden = state.hiddenNames
                // The first socket is that of this class.
                if state.ownSocket == nil { host.mark = state.mark }
                return true
            }
            guard isOpen else { throw AppleTalkNodeError.closed }
            do {
                try await host.start()
                let socket = try host.openSocket(number)
                state.withLock { state in
                    guard let index = state.hosts.firstIndex(where: { $0.host === host }) else { return }
                    state.hosts[index].hasStarted = true
                }
                return socket
            } catch {
                await host.stop()
                state.withLock { state in state.hosts.removeAll { $0.host === host } }
                throw error
            }
        }
    }

    public func isNextCable(_ network: UInt16) -> Bool {
        if let sharedHost { return sharedHost.isNextCable(network) }
        return state.withLock { $0.hosts }.contains { $0.host.isNextCable(network) }
    }

    private static var oneSocket: AppleTalkSocketHost.Options {
        var options = AppleTalkSocketHost.Options()
        options.stopsWithLastSocket = true
        return options
    }

    /// See ``AppleTalkSocketHost/isPrinterSocket(_:)``.
    public var printerSockets: any AppleTalkSocketSource { sharedHost?.printerSockets ?? self }

    // MARK: - Names

    /// The names that servers have registered on this network now.
    var registeredNames: [NBPName] {
        var all = state.withLock { $0.hosts.map(\.host) }
        if let sharedHost { all.append(sharedHost) }
        return all.flatMap(\.registeredNames).map { NBPName(object: $0.object, type: $0.type, zone: $0.zone) }
    }

    /// The addresses of this computer's nodes on this network.
    var ownAddresses: [AppleTalkAddress] {
        var all = state.withLock { $0.hosts.map(\.host) }
        if let sharedHost { all.append(sharedHost) }
        return all.compactMap(\.address)
    }

    /// The nodes that answer for `name`. Call it only while ``networksInReach()`` is not running, because both read
    /// from one socket.
    func nodes(named name: NBPName) async -> [AppleTalkAddress] {
        guard let socket = state.withLock({ $0.ownSocket }) else { return [] }
        let address = socket.boundAddress
        // A router asks on all cables of the zone, and Macs list the servers of all of them together.
        let router = await AppleTalkZoneDiscovery.probeRouter(
            io: socket, replySocket: address.socket, timeout: .milliseconds(400)
        )
        let found = try? await AppleTalkZoneDiscovery.nbpLookup(
            io: socket, localAddress: address, replySocket: address.socket, router: router,
            object: name.object, type: name.type, zone: name.zone,
            timeout: .milliseconds(900), retryInterval: .milliseconds(300)
        )
        // A name can hold characters that stand for others in a lookup (Ch. 7 p. 7-6).
        return (found ?? []).filter {
            AppleTalkNameCodec.equalsCaseInsensitive($0.object, name.object)
                && AppleTalkNameCodec.equalsCaseInsensitive($0.type, name.type)
        }.map { AppleTalkAddress(network: $0.network, node: $0.node, socket: 0) }
    }

    // MARK: - Networks that lead to the same place

    /// For which names on this network lookups stay unanswered (``AppleTalkSocketHost/hidden``).
    var hidden: AppleTalkHiddenNames {
        get { state.withLock { $0.hiddenNames } }
        set {
            let hosts = state.withLock { state in
                state.hiddenNames = newValue
                return state.hosts
            }
            for (host, _) in hosts { host.hidden = newValue }
            if case .shared(let host) = connection { host.hidden = newValue }
        }
    }

    /// The marks of this program's networks whose names a Mac on this network would find in its own zone.
    ///
    /// Each network answers a lookup for its mark. So this asks exactly the question that matters: whether
    /// a Mac here lists a server twice, once for each network. That is so when both interfaces are plugged
    /// into one cable, and also when a router joins two cables of one zone (*Inside AppleTalk, 2nd Ed.*,
    /// Ch. 7 pp. 7-11 to 7-12).
    ///
    /// - Returns: Those marks, and which of them are on this very cable.
    func networksInReach() async -> (all: Set<String>, onCable: Set<String>) {
        let (socket, mark) = state.withLock { ($0.ownSocket, $0.mark) }
        guard let socket, let mark else { return ([], []) }
        let address = socket.boundAddress
        let router = await AppleTalkZoneDiscovery.probeRouter(
            io: socket, replySocket: address.socket, timeout: .milliseconds(400)
        )
        func ask(_ router: AppleTalkRouterInfo?) async -> Set<String> {
            let found = try? await AppleTalkZoneDiscovery.nbpLookup(
                io: socket, localAddress: address, replySocket: address.socket, router: router,
                type: mark.type, timeout: .milliseconds(900), retryInterval: .milliseconds(300)
            )
            return Set((found ?? []).map(\.object)).subtracting([mark.object])
        }
        // A router repeats the question on its cables, also on this one. But a cable that a switch joins to
        // this one may have no router's answer yet, so ask there directly too.
        let onCable = await ask(nil)
        guard let router else { return (onCable, onCable) }
        return (await ask(router).union(onCable), onCable)
    }
}
