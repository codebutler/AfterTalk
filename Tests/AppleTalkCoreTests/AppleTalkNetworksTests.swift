// AppleTalkNetworksTests.swift
// AppleTalkCoreTests
//
// Servers that run on every network of the computer, over transports that the test controls.

import Foundation
import Synchronization
import Testing
import TestSupport
@testable import AppleTalkCore

private struct NoSuchLuck: Error {}

/// Cables that computers in the test are plugged into. A datagram reaches every other node of its cable.
private final class Cables: Sendable {
    /// An interface, by the name of its cable. Its name ends with the cable's: `en0@office`.
    actor Port: AppleTalkSelfAddressingIO {
        nonisolated let isNonExtendedLocalTalk = true
        nonisolated let isSingleSocketBound = false
        nonisolated let queue = DatagramQueue(capacity: 256)
        nonisolated let address: AppleTalkAddress
        nonisolated let cable: String
        private let cables: Cables

        init(cables: Cables, cable: String, node: UInt8) {
            self.cables = cables
            self.cable = cable
            address = AppleTalkAddress(network: 42, node: node, socket: 0)
        }

        func open(interface: String, promiscuous: Bool) throws { try cables.plugIn(self) }
        func close() {
            cables.unplug(self)
            queue.close()
        }
        func acquiredLocalAddress() -> AppleTalkAddress? { address }
        func setLocalAddress(network: UInt16, node: UInt8) {}
        func readDDP() async throws -> AppleTalkDatagram? { try await queue.pop() }
        func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) {
            cables.carry(AppleTalkDatagram(
                sourceNet: address.network, sourceNode: address.node, sourceSocket: sourceSocket,
                destinationNet: destination.network, destinationNode: destination.node,
                destinationSocket: destination.socket, protocolType: protocolType, payload: payload
            ), from: self)
        }
    }

    private struct State {
        var ports: [Port] = []
        var broken: Set<String> = []
        var opened = 0
        var nextNode: UInt8 = 1
        /// Cables that a router joins to one zone.
        var routed: Set<String> = []
    }
    private static let router = AppleTalkAddress(network: 42, node: 250, socket: 6)
    private let state = Mutex(State())

    func port(on cable: String) -> Port {
        Port(cables: self, cable: cable, node: state.withLock { state in
            state.nextNode += 1
            return state.nextNode
        })
    }

    func plugIn(_ port: Port) throws {
        try state.withLock { state in
            guard !state.broken.contains(port.cable) else { throw NoSuchLuck() }
            state.ports.append(port)
            state.opened += 1
        }
    }

    func unplug(_ port: Port) { state.withLock { $0.ports.removeAll { $0 === port } } }

    func join(_ names: Set<String>) { state.withLock { $0.routed = names } }

    /// The router's part: it answers GetNetInfo, repeats lookups on all its cables and passes on replies.
    private func route(_ datagram: AppleTalkDatagram, from sender: Port) {
        let (ports, routed) = state.withLock { ($0.ports, $0.routed) }
        guard routed.contains(sender.cable) else { return }
        func send(type: UInt8, to destination: AppleTalkAddress, _ payload: Data) -> AppleTalkDatagram {
            AppleTalkDatagram(
                sourceNet: Self.router.network, sourceNode: Self.router.node, sourceSocket: Self.router.socket,
                destinationNet: destination.network, destinationNode: destination.node,
                destinationSocket: destination.socket, protocolType: type, payload: payload
            )
        }
        let source = AppleTalkAddress(network: datagram.sourceNet, node: datagram.sourceNode, socket: datagram.sourceSocket)
        if datagram.protocolType == ZIPConstants.ddpProtocolType, datagram.payload.first == 5 {
            sender.queue.push(send(type: ZIPConstants.ddpProtocolType, to: source, ZIPBuilder.getNetInfoReply(
                flags: ZIPConstants.flagZoneInvalid | ZIPConstants.flagOnlyOneZone,
                networkRange: AppleTalkNetworkRange(start: 42, end: 42), requestedZoneName: "",
                multicastAddress: [9, 0, 7, 0, 0, 1], defaultZoneName: "*"
            )))
        } else if datagram.destinationNode == Self.router.node, datagram.protocolType == DDPConstants.protocolNBP {
            // A broadcast request becomes a lookup (Inside AppleTalk, Ch. 7 pp. 7-11 to 7-12).
            var lookup = datagram.payload
            lookup[lookup.startIndex] = 0x20 | (lookup[lookup.startIndex] & 0x0F)
            for port in ports where routed.contains(port.cable) {
                port.queue.push(send(type: DDPConstants.protocolNBP, to: AppleTalkAddress(network: 0, node: 0xFF, socket: 2), lookup))
            }
        } else if datagram.destinationNode != 0xFF {
            for port in ports where port.cable != sender.cable && routed.contains(port.cable) { port.queue.push(datagram) }
        }
    }

    func carry(_ datagram: AppleTalkDatagram, from sender: Port) {
        route(datagram, from: sender)
        for port in state.withLock({ $0.ports }) where port !== sender && port.cable == sender.cable {
            port.queue.push(datagram)
        }
    }

    func setBroken(_ cable: String, _ isBroken: Bool) {
        state.withLock { state in _ = isBroken ? state.broken.insert(cable).inserted : state.broken.remove(cable) != nil }
    }

    var openPorts: Int { state.withLock { $0.ports.count } }
    var opened: Int { state.withLock { $0.opened } }

    /// Ends the connections on a cable, as when a device breaks.
    func cut(_ cable: String) {
        for port in state.withLock({ $0.ports }) where port.cable == cable {
            unplug(port)
            port.queue.close()
        }
    }
}

/// The interfaces that the computer has now.
private final class Interfaces: Sendable {
    private let state: Mutex<(names: [String], numbers: [String: UInt32])>
    init(_ names: [String]) { state = Mutex((names, [:])) }
    var names: [String] {
        get { state.withLock { $0.names } }
        set { state.withLock { $0.names = newValue } }
    }
    func number(_ name: String) -> UInt32 { state.withLock { $0.numbers[name] ?? 1 } }
    func replug(_ name: String) { state.withLock { $0.numbers[name, default: 1] += 1 } }
}

@Suite("Servers on all networks", .timeLimit(.minutes(1)))
struct AppleTalkNetworksTests {
    private let cables = Cables()
    private let time = ManualSleep()

    private func networks(_ interfaces: Interfaces) -> AppleTalkNetworks {
        AppleTalkNetworks(
            find: { interfaces.names },
            make: { [cables] interface in
                let cable = interface.split(separator: "@").last.map(String.init) ?? interface
                return AppleTalkNetwork(interface: interface, io: cables.port(on: cable))
            },
            systemNumber: { interfaces.number($0) },
            sleep: time.sleep
        )
    }

    /// A server that only has a name.
    private func files(
        on networks: AppleTalkNetworks, name: String = "Files", refusing: @escaping @Sendable (String) -> Bool = { _ in false }
    ) -> AppleTalkNetworkService<any AppleTalkServerSocket> {
        AppleTalkNetworkService(on: networks) { network in
            guard !refusing(network.interface) else { throw NoSuchLuck() }
            let socket = try await network.bindSocket(nil)
            try socket.registerNBPName(object: name, type: "AFPServer", zone: "*")
            return socket
        } stop: { await $0.close() }
    }

    /// The servers that a Mac on `cable` lists.
    private func chooser(on cable: String) async throws -> [String] {
        try await withAppleTalkClient(cables.port(on: cable), interface: cable, replySocket: 200) {
            try await $0.lookUp(type: "AFPServer", timeout: .milliseconds(150)).map(\.object)
        }
    }

    private func interfaces(_ service: AppleTalkNetworkService<any AppleTalkServerSocket>) async -> [String] {
        await service.places.filter { $0.server != nil }.map(\.interface)
    }

    @Test("A server is on every network, and all servers share one node on each")
    func allNetworks() async throws {
        let networks = networks(Interfaces(["en0", "en1"]))
        let first = files(on: networks), second = files(on: networks, name: "More")
        try await first.start()
        try await second.start()
        #expect(await interfaces(first) == ["en0", "en1"])
        #expect(await interfaces(second) == ["en0", "en1"])
        #expect(cables.openPorts == 2)
        // The second network answers lookups once it is known to be another one.
        await networks.compare()
        #expect(try await chooser(on: "en0") == ["Files", "More"])
        #expect(try await chooser(on: "en1") == ["Files", "More"])

        await first.stop()
        #expect(try await chooser(on: "en1") == ["More"])
        await second.stop()
        #expect(cables.openPorts == 0)
        #expect(await networks.statuses.isEmpty)
    }

    @Test("A network that comes later gets the servers, and one that goes loses them")
    func networksComeAndGo() async throws {
        let interfaces = Interfaces([])
        let networks = networks(interfaces)
        let service = files(on: networks)
        try await service.start()
        #expect(await service.servers.isEmpty)

        interfaces.names = ["en5"]
        #expect(await time.finish(AppleTalkNetworks.watchInterval))
        #expect(await eventually { await self.interfaces(service) == ["en5"] })
        #expect(try await chooser(on: "en5") == ["Files"])

        interfaces.names = []
        await networks.refresh()
        #expect(await eventually { cables.openPorts == 0 })
        #expect(await service.servers.isEmpty)

        // Taken away and back between two looks: the old connection is dead.
        interfaces.names = ["en5"]
        await networks.refresh()
        #expect(await eventually { await self.interfaces(service) == ["en5"] })
        let before = cables.opened
        interfaces.replug("en5")
        await networks.refresh()
        #expect(await eventually { cables.opened == before + 1 && cables.openPorts == 1 })
        #expect(await eventually { await self.interfaces(service) == ["en5"] })
        await service.stop()
    }

    @Test("A network that can't be used does not keep the server off another one, and is tried again")
    func brokenNetwork() async throws {
        cables.setBroken("en0", true)
        let networks = networks(Interfaces(["en0", "en1"]))
        let service = files(on: networks)
        try await service.start()
        #expect(await interfaces(service) == ["en1"])
        guard case .failed = await networks.statuses.first?.state else {
            Issue.record("en0 should have failed")
            return
        }
        cables.setBroken("en0", false)
        await networks.refresh()
        #expect(await eventually { await self.interfaces(service) == ["en0", "en1"] })
        await service.stop()
    }

    @Test("A connection that ends is opened again")
    func endedConnection() async throws {
        let networks = networks(Interfaces(["en0"]))
        let service = files(on: networks)
        try await service.start()
        cables.cut("en0")
        #expect(await eventually {
            await networks.refresh()
            return cables.opened == 2
        })
        #expect(await eventually { await self.interfaces(service) == ["en0"] })
        #expect(try await chooser(on: "en0") == ["Files"])
        await service.stop()
    }

    @Test("A server that fails on one network runs on the others, and reports it once")
    func failingServer() async throws {
        let fails = Mutex(true)
        let failures = Mutex<[String]>([])
        let networks = networks(Interfaces(["en0", "en1"]))
        let service = AppleTalkNetworkService(on: networks) { network in
            if network.interface == "en0", fails.withLock({ $0 }) { throw NoSuchLuck() }
            return network.interface
        } stop: { _ in } onEvent: { event in
            if case .failed(let interface, _) = event { failures.withLock { $0.append(interface) } }
        }
        try await service.start()
        #expect(await service.servers == ["en1"])
        #expect(await service.places.filter { $0.problem != nil }.map(\.interface) == ["en0"])
        for _ in 0..<6 { await networks.refresh() }
        fails.withLock { $0 = false }
        #expect(await eventually {
            await networks.refresh()
            return await service.servers == ["en0", "en1"]
        })
        #expect(await service.places.allSatisfy { $0.problem == nil })
        #expect(failures.withLock { $0 } == ["en0"])
        await service.stop()
    }

    @Test("On a network that the user chose, a server that can't start fails, and nothing stays open")
    func oneChosenNetwork() async throws {
        let networks = AppleTalkNetworks(only: "office") { [cables] in
            AppleTalkNetwork(interface: $0, io: cables.port(on: $0))
        }
        cables.setBroken("office", true)
        await #expect(throws: NoSuchLuck.self) { try await files(on: networks).start() }
        cables.setBroken("office", false)
        await #expect(throws: NoSuchLuck.self) { try await files(on: networks, refusing: { _ in true }).start() }
        #expect(cables.openPorts == 0)
        let service = files(on: networks)
        try await service.start()
        #expect(await interfaces(service) == ["office"])
        await service.stop()
    }

    @Test("Two interfaces on one cable show each server once, and the second takes over from the first")
    func sameCableTwice() async throws {
        let interfaces = Interfaces(["en0@office", "en1@office", "en2@lab"])
        let networks = networks(interfaces)
        let service = files(on: networks)
        try await service.start()
        #expect(await self.interfaces(service).count == 3)
        // Never listed twice, also before the networks are compared.
        #expect(try await chooser(on: "office").count <= 1)
        #expect(await eventually { await networks.statuses.map(\.sameNetworkAs) == [nil, "en0@office", nil] })
        await networks.compare()
        #expect(try await chooser(on: "office") == ["Files"])
        #expect(try await chooser(on: "lab") == ["Files"])

        interfaces.names = ["en1@office", "en2@lab"]
        await networks.refresh()
        #expect(await eventually { (try? await self.chooser(on: "office")) == ["Files"] })
        #expect(await networks.statuses.map(\.sameNetworkAs) == [nil, nil])
        await service.stop()
    }

    @Test("A lookup on all networks asks one that has two interfaces only once")
    func clientsOfOneCable() async throws {
        let networks = networks(Interfaces(["en0@office", "en1@office", "en2@lab"]))
        let asked = try await withAppleTalkClients(on: networks) { $0.count }
        #expect(asked == 2)
    }

    @Test("A name that another computer has too is reported, until that one is gone")
    func takenName() async throws {
        let networks = networks(Interfaces(["en0@office", "en1@office", "en2@lab"]))
        let other = AppleTalkSocketHost(io: cables.port(on: "office"), interface: "other")
        try await other.start()
        try other.openSocket(200).registerNBPName(object: "FILES", type: "AFPServer", zone: "*")
        let service = files(on: networks), free = files(on: networks, name: "More")
        try await service.start()
        try await free.start()
        @Sendable func taken() async -> [String?] { await service.places.sorted { $0.interface < $1.interface }.map(\.takenName) }
        #expect(await eventually(within: .seconds(40)) { await taken() == ["Files", "Files", nil] })
        let places = await service.places.map { AppleTalkServedNetwork($0, address: nil) }
        #expect(places.filter { $0.warning?.contains("“Files”") == true }.count == 2)

        await other.stop()
        for _ in 0..<AppleTalkNetworks.compareEvery { #expect(await time.finish(AppleTalkNetworks.watchInterval)) }
        #expect(await eventually(within: .seconds(40)) { await taken() == [nil, nil, nil] })
        // This computer's own interfaces on one cable are no other computer.
        await networks.compare()
        #expect(await free.places.allSatisfy { $0.takenName == nil })
        await service.stop()
        await free.stop()
    }

    @Test("A computer with the same name on another cable of the zone is reported too")
    func takenNameInZone() async throws {
        cables.join(["office", "lab"])
        let networks = networks(Interfaces(["office"]))
        let other = AppleTalkSocketHost(io: cables.port(on: "lab"), interface: "other")
        try await other.start()
        try other.openSocket(200).registerNBPName(object: "Files", type: "AFPServer", zone: "*")
        let service = files(on: networks)
        try await service.start()
        #expect(await eventually(within: .seconds(40)) { await service.places.first?.takenName == "Files" })
        await service.stop()
        await other.stop()
    }

    @Test("A name for one cable is shown on each cable of a zone, and once where two interfaces share a cable")
    func namesForOneCable() async throws {
        cables.join(["office", "lab"])
        let networks = networks(Interfaces(["en0@office", "en1@lab", "en2@lab"]))
        let service = files(on: networks)
        try await service.start()
        for place in await service.places {
            let socket = try #require(place.server)
            try socket.answerNBPLookups { request in
                let name = NBPRegisteredName(
                    object: "Lobby", type: "Room", zone: "*", socket: socket.boundAddress.socket, isForCableOnly: true
                )
                return name.matches(object: request.object, type: request.type) ? [name] : []
            }
        }
        #expect(await eventually {
            await networks.statuses.map(\.sameNetworkAs) == [nil, "en0@office", "en0@office"]
        })
        for _ in 0..<2 {
            for cable in ["office", "lab"] {
                let rooms = try await withAppleTalkClient(cables.port(on: cable), interface: cable, replySocket: 200) {
                    try await $0.lookUp(type: "Room", timeout: .milliseconds(150)).map(\.object)
                }
                #expect(rooms.contains("Lobby"), "\(cable)")
            }
            // Directly on the cable, without the router.
            cables.join([])
            for (cable, files) in [("office", ["Files"]), ("lab", [])] {
                #expect(try await chooser(on: cable) == files)
                let rooms = try await withAppleTalkClient(cables.port(on: cable), interface: cable, replySocket: 200) {
                    try await $0.lookUp(type: "Room", timeout: .milliseconds(150)).count
                }
                #expect(rooms == 1, "\(cable)")
            }
            cables.join(["office", "lab"])
            await networks.compare()
        }
        await service.stop()
    }

    @Test("Of two interfaces on one cable, the one where the server runs shows it")
    func sameCableWithFailure() async throws {
        let fails = Mutex(true)
        let networks = networks(Interfaces(["en0@office", "en1@office"]))
        let service = files(on: networks) { $0 == "en0@office" && fails.withLock { $0 } }
        try await service.start()
        #expect(await eventually { await networks.statuses.map(\.sameNetworkAs) == ["en1@office", nil] })
        #expect(try await chooser(on: "office") == ["Files"])
        fails.withLock { $0 = false }
        for _ in 0..<3 { await networks.refresh() }
        #expect(await eventually { await networks.statuses.map(\.sameNetworkAs) == [nil, "en0@office"] })
        #expect(try await chooser(on: "office") == ["Files"])
        await service.stop()
    }

    @Test("The mark that tells networks apart is not in a list of all names")
    func markIsSecret() async throws {
        let networks = networks(Interfaces(["en0"]))
        let service = files(on: networks)
        try await service.start()
        let names = try await withAppleTalkClient(cables.port(on: "en0"), interface: "en0", replySocket: 200) {
            try await $0.lookUp(type: "=", timeout: .milliseconds(150))
        }
        #expect(names.map(\.type) == ["AFPServer"])
        await service.stop()
    }

    @Test("Stopping while a server starts stops that server too")
    func stopDuringStart() async throws {
        let started = Mutex(0), stopped = Mutex(0)
        let gate = ManualSleep()
        let networks = networks(Interfaces(["en0"]))
        let service = AppleTalkNetworkService(on: networks) { _ in
            started.withLock { $0 += 1 }
            // Ends late, as a server does that can't be cancelled.
            await Task { try? await gate.sleep(.seconds(1)) }.value
        } stop: { stopped.withLock { $0 += 1 } }
        async let start: Void = service.start()
        #expect(await eventually { gate.pending.count == 1 })
        let other = files(on: networks)
        async let stop: Void = service.stop()
        await gate.finish(.seconds(1))
        await stop
        _ = try? await start
        #expect(started.withLock { $0 } == 1)
        #expect(stopped.withLock { $0 } == 1)
        await #expect(throws: CancellationError.self) { try await service.start() }
        // The networks work for the next server.
        try await other.start()
        #expect(await interfaces(other) == ["en0"])
        await other.stop()
    }

    @Test("Where each socket needs a connection of its own, each has a node, and all are closed at the end")
    func oneConnectionPerSocket() async throws {
        let networks = AppleTalkNetworks(
            find: { ["en0", "en1"] },
            make: { [cables] interface in
                AppleTalkNetwork(interface: interface, openingEachSocket: { _ in cables.port(on: "office") })
            },
            sleep: time.sleep
        )
        let service = files(on: networks), other = files(on: networks, name: "More")
        try await service.start()
        try await other.start()
        #expect(cables.openPorts == 6)
        #expect(await eventually { await networks.statuses.map(\.sameNetworkAs) == [nil, "en0"] })
        #expect(try await chooser(on: "office") == ["Files", "More"])
        await other.stop()
        #expect(cables.openPorts == 4)
        await service.stop()
        #expect(cables.openPorts == 0)
    }
}
