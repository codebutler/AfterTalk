// AppleTalkNetworks.swift
// AppleTalkCore
//
// Runs servers on every network that this computer is on, also on one that is plugged in later.
//
// - Inside AppleTalk, Second Edition (1990), Chapter 4: Datagram Delivery Protocol (nodes and sockets)
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (names, p. 7-5)

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
import Utilities

private let logger = Logger(label: "com.codebutler.aftertalk.networks")

/// The networks that this computer is on, for all servers of a program.
///
/// A server says how to start and stop itself on one network, with ``AppleTalkNetworkService``. This class
/// does the rest: it opens one node on each network, which the servers share, starts every server on it,
/// stops them when the network goes away, and tries again when something fails. A network that does not
/// work never holds up another one.
///
/// Two interfaces can lead to one network, such as Wi-Fi and Ethernet. Macs would then list each server
/// twice. So the later of the two does not answer name lookups as long as the earlier one is there.
///
/// The networks are open only while there is a server.
public actor AppleTalkNetworks {
    /// A network, as shown to people.
    public struct Status: Sendable, Equatable {
        public enum State: Sendable, Equatable {
            case opening
            case open(AppleTalkAddress)
            /// Why it can't be used now. It is tried again.
            case failed(String)
        }

        public let interface: String
        public var state: State
        /// The interface through which Macs on this network find the servers already.
        public var sameNetworkAs: String?

        public init(interface: String, state: State, sameNetworkAs: String? = nil) {
            self.interface = interface
            self.state = state
            self.sameNetworkAs = sameNetworkAs
        }
    }

    /// How a server joins a network. The result is given back to `stop`.
    fileprivate struct Joining: Sendable {
        let start: @Sendable (AppleTalkNetwork) async throws -> any Sendable
        let stop: @Sendable (any Sendable) async -> Void
        let changed: @Sendable (AppleTalkNetworkEvent<any Sendable>) async -> Void
    }

    /// One interface, from when it is found until it is gone. A task of its own opens the network and
    /// starts and stops the servers on it, one step after the other.
    ///
    /// `Sendable` without a check, because only ``AppleTalkNetworks`` has it and touches it on its actor.
    private final class Member: @unchecked Sendable {
        let interface: String
        /// The system's number of the interface. A new one means that it was taken away and came back.
        let systemNumber: UInt32
        let order: Int
        let mark: NBPName
        var isWanted = true
        var state = Status.State.opening
        /// Why the network could not be opened, while ``state`` is `failed`.
        var openError: (any Error)?
        var network: AppleTalkNetwork?
        /// The interface whose servers the Macs here find too.
        var hiddenBehind: Int?
        /// Comparisons that did not find the earlier network any more.
        var misses = 0
        /// What runs here, with how to stop it.
        var servers: [Int: (server: any Sendable, joining: Joining)] = [:]
        var problems: [Int: (error: any Error, retryAt: Int)] = [:]
        /// The names that each server registered when it started, with whether another computer has the same.
        var names: [Int: [NBPName: NameCheck]] = [:]
        /// The step that is going on now, which a stop cancels.
        var cancelStep: (service: Int?, cancel: () -> Void)?
        var task: Task<Void, Never>?
        /// How often the interfaces were looked for so far, as seen by this member.
        var rounds = 0
        let wakeUps: AsyncStream<Void>
        let wakeUp: AsyncStream<Void>.Continuation

        init(interface: String, systemNumber: UInt32, order: Int, mark: NBPName) {
            self.interface = interface
            self.systemNumber = systemNumber
            self.order = order
            self.mark = mark
            (wakeUps, wakeUp) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        }

        func nextWakeUp() async { _ = await wakeUps.first { _ in true } }

        /// Whether `service` runs here or is about to.
        func isBusy(with service: Int) -> Bool { servers[service] != nil || cancelStep?.service == service }

        /// Whether nothing more is to be done now for `service`.
        func isSettled(_ service: Int) -> Bool {
            if servers[service] != nil || problems[service] != nil { return true }
            if case .failed = state { return true }
            return !isWanted
        }
    }

    private enum NameCheck: Equatable {
        case due(wasTaken: Bool), unique, taken
        /// Also while it is checked again, so that the warning does not come and go.
        var isTaken: Bool { self == .taken || self == .due(wasTaken: true) }
    }

    private let find: @Sendable () async -> [String]
    private let make: @Sendable (_ interface: String) async throws -> AppleTalkNetwork
    private let systemNumber: @Sendable (_ interface: String) -> UInt32
    /// Whether the user chose one network. Then a server that can't start on it does not start at all.
    fileprivate let isOneChosenNetwork: Bool
    private let sleep: @Sendable (Duration) async throws -> Void
    /// No other program has names of this type.
    private let markType = "AfterTalk \(String(UInt64.random(in: .min ... .max), radix: 36))"

    private var members: [Member] = []
    /// Members that are gone but still stop their servers. An interface is opened again only after that.
    private var leaving: [Member] = []
    private var nextOrder = 0
    private var services: [Int: Joining] = [:]
    private var nextService = 0
    private var watching: Task<Void, Never>?
    private var comparing: Task<Void, Never>?
    private var compareAgain = false
    private var isComparing = false
    private var finds = (started: 0, applied: 0)
    private var waiters: [(isDone: (isolated AppleTalkNetworks) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

    /// How often to look for interfaces, and for servers that could not start.
    static let watchInterval = Duration.seconds(5)
    /// Rounds of ``watchInterval`` between two comparisons of the networks.
    static let compareEvery = 6

    /// - Parameters:
    ///   - find: The interfaces to use now, the preferred one first. Asked again every few seconds.
    ///   - make: Makes the connection to an interface, without opening it.
    public init(
        find: @escaping @Sendable () async -> [String],
        make: @escaping @Sendable (_ interface: String) async throws -> AppleTalkNetwork
    ) {
        self.init(find: find, make: make, systemNumber: Self.systemNumber, sleep: { try await Task.sleep(for: $0) })
    }

    /// Only the network at `interface`, because the user chose it. Unlike with networks that were found,
    /// ``AppleTalkNetworkService/start()`` fails when the server can't run on it.
    public init(only interface: String, make: @escaping @Sendable (_ interface: String) async throws -> AppleTalkNetwork) {
        self.init(
            find: { [interface] }, make: make, isOneChosenNetwork: true, systemNumber: Self.systemNumber,
            sleep: { try await Task.sleep(for: $0) }
        )
    }

    /// Lets tests control the time.
    init(
        find: @escaping @Sendable () async -> [String],
        make: @escaping @Sendable (_ interface: String) async throws -> AppleTalkNetwork,
        isOneChosenNetwork: Bool = false,
        systemNumber: @escaping @Sendable (_ interface: String) -> UInt32 = { _ in 0 },
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.find = find
        self.make = make
        self.isOneChosenNetwork = isOneChosenNetwork
        self.systemNumber = systemNumber
        self.sleep = sleep
    }

    @Sendable private static func systemNumber(of interface: String) -> UInt32 {
        #if os(WASI)
        0
        #else
        PlatformFactory.interfaceIndex(interface)
        #endif
    }

    /// The networks, the one that was found first comes first. Empty while there is no server.
    public var statuses: [Status] {
        members.map { member in
            var state = member.state
            if case .open = state, let address = member.network?.address { state = .open(address) }
            let first = members.first { $0.order == member.hiddenBehind }
            return Status(interface: member.interface, state: state, sameNetworkAs: first?.interface)
        }
    }

    // MARK: - Services

    fileprivate func add(_ joining: Joining) async -> Int {
        let id = nextService
        nextService += 1
        services[id] = joining
        if watching == nil {
            watching = Task { [weak self, sleep] in
                var round = 0
                while !Task.isCancelled {
                    do { try await sleep(Self.watchInterval) } catch { return }
                    round += 1
                    await self?.refresh()
                    if round % Self.compareEvery == 0 {
                        await self?.checkTakenNamesAgain()
                        await self?.startComparing()
                    }
                }
            }
        }
        await refresh()
        return id
    }

    /// Returns when every network of now has started the server, or could not.
    fileprivate func waitUntilSettled(_ service: Int) async {
        let waitedFor = members
        await wait { networks in
            networks.services[service] == nil || waitedFor.allSatisfy { $0.isSettled(service) }
        }
    }

    fileprivate func remove(_ service: Int) async {
        guard services.removeValue(forKey: service) != nil else { return }
        let involved = members + leaving
        for member in involved {
            if let step = member.cancelStep, step.service == service { step.cancel() }
            member.wakeUp.yield()
        }
        if services.isEmpty {
            watching?.cancel()
            watching = nil
            members.forEach(close)
            for member in involved { await member.task?.value }
        }
        await wait { _ in !involved.contains { $0.isBusy(with: service) } }
        for member in involved { member.problems[service] = nil }
        settled()
    }

    fileprivate func places(of service: Int) -> [AppleTalkNetworkPlace<any Sendable>] {
        members.map { member in
            AppleTalkNetworkPlace(
                interface: member.interface, server: member.servers[service]?.server,
                problem: member.openError ?? member.problems[service]?.error,
                sameNetworkAs: members.first { $0.order == member.hiddenBehind }?.interface,
                takenName: member.names[service]?.filter(\.value.isTaken).map(\.key.object).min()
            )
        }
    }

    /// Returns when it is known which of the networks that are open now are the same.
    fileprivate func waitUntilCompared() async {
        await wait { networks in
            !(networks.compareAgain || networks.isComparing) || networks.members.filter { $0.network != nil }.count < 2
        }
    }

    private func wait(until isDone: @escaping (isolated AppleTalkNetworks) -> Bool) async {
        guard !isDone(self) else { return }
        await withCheckedContinuation { waiters.append((isDone, $0)) }
    }

    /// Call after each change that something may wait for.
    private func settled() {
        waiters.removeAll { waiter in
            guard waiter.isDone(self) else { return false }
            waiter.continuation.resume()
            return true
        }
    }

    // MARK: - Finding interfaces

    /// Looks for interfaces that came or went. This also happens by itself every few seconds. Call it
    /// when the user has just changed which networks to use.
    public func refresh() async {
        guard !services.isEmpty else { return }
        finds.started += 1
        let number = finds.started
        let found = await find()
        // Of answers that overtake each other, the one asked for last counts.
        guard number > finds.applied, !services.isEmpty else { return }
        finds.applied = number

        for member in members {
            if !found.contains(member.interface) || systemNumber(member.interface) != member.systemNumber {
                logger.info("\(member.interface) is gone")
                close(member)
            }
        }
        for interface in found where !members.contains(where: { $0.interface == interface }) {
            let member = Member(
                interface: interface, systemNumber: systemNumber(interface), order: nextOrder,
                mark: NBPName(object: String(nextOrder), type: markType)
            )
            nextOrder += 1
            members.append(member)
            let previous = leaving.last { $0.interface == interface }?.task
            member.task = Task {
                await previous?.value
                await self.run(member)
            }
        }
        for member in members {
            member.rounds += 1
            member.wakeUp.yield()
        }
        settled()
    }

    /// Ends the member's task, which stops the servers and leaves the network.
    private func close(_ member: Member) {
        guard member.isWanted else { return }
        member.isWanted = false
        members.removeAll { $0 === member }
        member.cancelStep?.cancel()
        member.wakeUp.yield()
        leaving.append(member)
        startComparing()
        settled()
    }

    // MARK: - One network

    private func run(_ member: Member) async {
        var failures = 0
        while member.isWanted {
            do {
                let network = try await open(member)
                failures = 0
                await serve(on: network, member: member)
                member.network = nil
                member.state = .opening
                await network.stop()
                startComparing()
            } catch {
                guard member.isWanted else { break }
                if failures == 0 { logger.warning("\(member.interface) can't be used: \(error)") }
                failures += 1
                member.state = .failed(appleTalkNetworkProblem(error))
                member.openError = error
                settled()
                // Wait longer each time, up to a minute.
                let retryAt = member.rounds + min(1 << min(failures - 1, 4), 12)
                while member.isWanted, member.rounds < retryAt { await member.nextWakeUp() }
            }
        }
        leaving.removeAll { $0 === member }
        settled()
    }

    private func open(_ member: Member) async throws -> AppleTalkNetwork {
        let network = try await make(member.interface)
        member.hiddenBehind = nil
        member.misses = 0
        let mark = member.mark
        let start = Task { try await network.start(mark: mark) }
        member.cancelStep = (nil, { start.cancel() })
        defer { member.cancelStep = nil }
        try await start.value
        guard member.isWanted else {
            await network.stop()
            throw CancellationError()
        }
        // Servers start on it only now. Of networks that open at the same time, the second one to get here
        // answers no lookups until it is known that the first is another network.
        network.hidden = members.contains { $0 !== member && $0.network != nil } ? .all : .nothing
        member.network = network
        member.openError = nil
        if let address = network.address { member.state = .open(address) }
        logger.info("AppleTalk is on at \(member.interface)")
        startComparing()
        return network
    }

    /// Starts and stops servers until the network is gone, and has stopped them all when it returns.
    private func serve(on network: AppleTalkNetwork, member: Member) async {
        while member.isWanted, !network.isClosed {
            if let ended = member.servers.keys.sorted().first(where: { services[$0] == nil }) {
                await leave(ended, member: member)
            } else if let next = services.keys.sorted().first(where: { isDue($0, on: member) }) {
                await join(next, network: network, member: member)
            } else {
                await member.nextWakeUp()
            }
        }
        for service in member.servers.keys.sorted().reversed() { await leave(service, member: member) }
        member.problems = [:]
        member.names = [:]
    }

    private func isDue(_ service: Int, on member: Member) -> Bool {
        member.servers[service] == nil && (member.problems[service]?.retryAt ?? 0) <= member.rounds
    }

    private func join(_ service: Int, network: AppleTalkNetwork, member: Member) async {
        guard let joining = services[service] else { return }
        let namesBefore = Set(network.registeredNames)
        let start = Task { try await joining.start(network) }
        member.cancelStep = (service, { start.cancel() })
        switch await start.result {
        case .success(let server):
            member.servers[service] = (server, joining)
            let names = network.registeredNames.filter { !namesBefore.contains($0) }
            if !names.isEmpty {
                member.names[service] = Dictionary(names.map { ($0, .due(wasTaken: false)) }) { first, _ in first }
                startChecking()
            }
            if member.problems.removeValue(forKey: service) != nil { startComparing() }
            member.cancelStep = nil
            settled()
            await joining.changed(.started(interface: member.interface, server: server))
        case .failure(let error):
            member.cancelStep = nil
            let isNew = member.problems[service] == nil
            // A server that was stopped meanwhile has no problem.
            if services[service] != nil, member.isWanted, !network.isClosed {
                member.problems[service] = (error, member.rounds + 2)
                if isNew {
                    startComparing()
                    await joining.changed(.failed(interface: member.interface, error: error))
                }
            }
            settled()
        }
    }

    private func leave(_ service: Int, member: Member) async {
        guard let (server, joining) = member.servers[service] else { return }
        await joining.stop(server)
        member.servers[service] = nil
        member.names[service] = nil
        settled()
        await joining.changed(.stopped(interface: member.interface))
    }

    // MARK: - Networks that lead to the same place

    /// Compares the networks soon, once at a time.
    private func startComparing() {
        compareAgain = true
        startChecking()
    }

    /// Does what is to be found out about the networks, one after the other, because it all uses one socket.
    private func startChecking() {
        guard comparing == nil else { return }
        comparing = Task {
            while true {
                if self.compareAgain {
                    self.compareAgain = false
                    self.isComparing = true
                    await self.compare()
                    self.isComparing = false
                    self.settled()
                } else if let (member, service, name) = self.nextName() {
                    await self.check(name, of: service, on: member)
                } else {
                    break
                }
            }
            self.comparing = nil
        }
    }

    // MARK: - Names that another computer has too

    /// The other computer may have another name by now.
    private func checkTakenNamesAgain() {
        for member in members {
            for service in member.names.keys {
                member.names[service] = member.names[service]?.mapValues { $0 == .taken ? .due(wasTaken: true) : $0 }
            }
        }
    }

    private func nextName() -> (Member, service: Int, NBPName)? {
        for member in members where member.network != nil {
            for (service, names) in member.names {
                if let name = names.first(where: { $0.value == .due(wasTaken: false) || $0.value == .due(wasTaken: true) })?.key { return (member, service, name) }
            }
        }
        return nil
    }

    /// Looks whether another computer has `name`: two servers with one name can't be told apart in the Chooser.
    ///
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 7 ("Name registration") refuses the name then. This server keeps running with
    /// it, because Macs that know its address, and those of other networks, can use it all the same. The user is told.
    private func check(_ name: NBPName, of service: Int, on member: Member) async {
        guard let network = member.network else { return }
        // An address can change meanwhile. The networks that are closing may still answer.
        var own = ownAddresses
        let others = await network.nodes(named: name)
        own.formUnion(ownAddresses)
        guard member.names[service]?[name] != nil else { return }
        let isTaken = others.contains { !own.contains($0) }
        if isTaken {
            logger.warning("Another computer on \(member.interface) is also called '\(name.object)' (\(name.type))")
        }
        member.names[service]?[name] = isTaken ? .taken : .unique
    }

    private var ownAddresses: Set<AppleTalkAddress> {
        Set((members + leaving).compactMap(\.network).flatMap(\.ownAddresses))
    }

    /// Finds out which networks are the same, and lets only the first of them answer name lookups.
    func compare() async {
        // One on which a server can't start comes later, so that it does not hide where the server runs.
        let open = members.filter { $0.network != nil }
            .sorted { ($0.problems.count, $0.order) < ($1.problems.count, $1.order) }
        var inReach: [Int: (all: Set<String>, onCable: Set<String>)] = [:]
        if open.count > 1 {
            await withTaskGroup(of: (Int, (all: Set<String>, onCable: Set<String>)).self) { group in
                for member in open where member.hiddenBehind == nil || member.network?.hidden == .routable {
                    guard let network = member.network else { continue }
                    let order = member.order
                    group.addTask { (order, await network.networksInReach()) }
                }
                for await (order, found) in group { inReach[order] = found }
            }
        }
        // Some may have gone meanwhile, and the next comparison sees the new ones.
        let still = open.filter { member in members.contains { $0 === member } && member.network != nil }
        for (index, member) in still.enumerated() {
            let first = still[..<index].first { earlier in
                earlier.hiddenBehind == nil && (
                    inReach[earlier.order]?.all.contains(member.mark.object) == true
                        || inReach[member.order]?.all.contains(earlier.mark.object) == true
                )
            }
            let sharesCable = still[..<index].contains { earlier in
                earlier.network?.hidden != .all && (
                    inReach[earlier.order]?.onCable.contains(member.mark.object) == true
                        || inReach[member.order]?.onCable.contains(earlier.mark.object) == true
                )
            }
            if let first {
                if member.hiddenBehind == nil {
                    logger.info("\(member.interface) leads to the same network as \(first.interface)")
                }
                member.hiddenBehind = first.order
                member.misses = 0
                member.network?.hidden = sharesCable ? .all : .routable
            } else if let behind = member.hiddenBehind, still[..<index].contains(where: { $0.order == behind }),
                      member.misses == 0 {
                // One comparison can fail because packets were lost.
                member.misses = 1
            } else {
                member.hiddenBehind = nil
                member.misses = 0
                member.network?.hidden = .nothing
            }
        }
        settled()
    }
}

/// What happened to a server on one network.
public enum AppleTalkNetworkEvent<Server: Sendable>: Sendable {
    case started(interface: String, server: Server)
    case stopped(interface: String)
    /// It is tried again, without another event if that fails too.
    case failed(interface: String, error: any Error)
}

/// How a server does on one network.
public struct AppleTalkNetworkPlace<Server: Sendable>: Sendable {
    public let interface: String
    /// `nil` while it is not running there.
    public let server: Server?
    /// Why it is not running, if that failed. It is tried again.
    public let problem: (any Error)?
    /// The interface through which Macs on this network find the server already.
    public let sameNetworkAs: String?
    /// The server's name, if another computer on this network has it too.
    public var takenName: String?
}

/// A network that a server runs on, or should, as shown to people.
public struct AppleTalkServedNetwork: Sendable, Equatable {
    public var interface: String
    /// Where the server is reached. `nil` while it is not running on this network.
    public var address: AppleTalkAddress?
    /// Why it is not running there.
    public var problem: String?
    /// The interface through which Macs on this network find the server already.
    public var sameNetworkAs: String?
    /// What is wrong although the server runs there.
    public var warning: String?

    public init(
        interface: String, address: AppleTalkAddress?, problem: String? = nil, sameNetworkAs: String? = nil,
        warning: String? = nil
    ) {
        self.interface = interface
        self.address = address
        self.problem = problem
        self.sameNetworkAs = sameNetworkAs
        self.warning = warning
    }

    public init<Server>(_ place: AppleTalkNetworkPlace<Server>, address: AppleTalkAddress?) {
        self.init(
            interface: place.interface, address: address, problem: place.problem.map(appleTalkNetworkProblem),
            sameNetworkAs: place.sameNetworkAs,
            warning: place.takenName.map {
                "Another computer is also called “\($0)”, so Macs can't tell the two apart. Change the name of one of them."
            }
        )
    }

    /// Such as `65280.12.204`, or `65280.12` for a server with several sockets.
    public var addressText: String? {
        address.map { "\($0.network).\($0.node)" + ($0.socket == 0 ? "" : ".\($0.socket)") }
    }
}

private func appleTalkNetworkProblem(_ error: any Error) -> String {
    #if os(WASI)
    return "\(error)"
    #else
    return (error as? any LocalizedError)?.errorDescription ?? "\(error)"
    #endif
}

/// A server that runs on all ``AppleTalkNetworks``.
///
/// `Server` is what runs on one network. It can be a server object for each network, or just the name of
/// the interface, if one object serves all networks.
public final class AppleTalkNetworkService<Server: Sendable>: @unchecked Sendable {
    private enum Phase {
        case new, starting, running(Int), stopped
    }

    private let networks: AppleTalkNetworks
    private let joining: AppleTalkNetworks.Joining
    private let lock = PlatformLock()
    private var phase = Phase.new

    /// - Parameters:
    ///   - start: Starts the server on a network. After an error there must be nothing left to stop.
    ///   - stop: Stops what `start` returned. Also called when the network is gone already.
    ///   - onEvent: Told about each change.
    public init(
        on networks: AppleTalkNetworks,
        start: @escaping @Sendable (AppleTalkNetwork) async throws -> Server,
        stop: @escaping @Sendable (Server) async -> Void,
        onEvent: @escaping @Sendable (AppleTalkNetworkEvent<Server>) async -> Void = { _ in }
    ) {
        self.networks = networks
        joining = AppleTalkNetworks.Joining(
            start: { try await start($0) },
            stop: { if let server = $0 as? Server { await stop(server) } },
            changed: { event in
                switch event {
                case .started(let interface, let server):
                    if let server = server as? Server { await onEvent(.started(interface: interface, server: server)) }
                case .stopped(let interface): await onEvent(.stopped(interface: interface))
                case .failed(let interface, let error): await onEvent(.failed(interface: interface, error: error))
                }
            }
        )
    }

    /// Starts the server on all networks, and on those that come later. Returns when each network of now
    /// has started it, or could not: see ``places``.
    ///
    /// It is no error if there is no network yet, or none that works.
    /// - Throws: `CancellationError` if ``stop()`` was called. With ``AppleTalkNetworks/init(only:make:)``
    ///   also the reason why the server can't run there. It is stopped then.
    public func start() async throws {
        let isNew = lock.withLock {
            guard case .new = phase else { return false }
            phase = .starting
            return true
        }
        guard isNew else { throw CancellationError() }
        let id = await networks.add(joining)
        let isWanted = lock.withLock {
            guard case .starting = phase else { return false }
            phase = .running(id)
            return true
        }
        guard isWanted else {
            await networks.remove(id)
            throw CancellationError()
        }
        await networks.waitUntilSettled(id)
        guard self.id != nil else { throw CancellationError() }
        if networks.isOneChosenNetwork, let place = await places.first, place.server == nil {
            await stop()
            throw place.problem ?? CancellationError()
        }
    }

    /// Stops the server on all networks. It can't be started again.
    public func stop() async {
        let id: Int? = lock.withLock {
            defer { phase = .stopped }
            if case .running(let id) = phase { return id }
            return nil
        }
        if let id { await networks.remove(id) }
    }

    private var id: Int? {
        if case .running(let id) = lock.withLock({ phase }) { id } else { nil }
    }

    /// Every network of now, the one that was found first comes first. Empty while the service is stopped.
    public var places: [AppleTalkNetworkPlace<Server>] {
        get async {
            guard let id else { return [] }
            return await networks.places(of: id).map { place in
                AppleTalkNetworkPlace(
                    interface: place.interface, server: place.server as? Server, problem: place.problem,
                    sameNetworkAs: place.sameNetworkAs, takenName: place.takenName
                )
            }
        }
    }

    /// The servers that run now.
    public var servers: [Server] {
        get async { await places.compactMap(\.server) }
    }

    /// Returns when it is known which networks are the same, which takes a second or two after ``start()``. Before
    /// that, ``serversByNetwork`` can have two servers for one network.
    public func waitUntilCompared() async { await networks.waitUntilCompared() }

    /// The servers that run now, only one for a network that is reached through several interfaces.
    public var serversByNetwork: [Server] {
        get async { await places.filter { $0.sameNetworkAs == nil }.compactMap(\.server) }
    }
}
