// AppleTalkSocketHostTests.swift
// AppleTalkCoreTests
//
// The host that gives servers their sockets on LToUDP, TashTalk, AURP and peer-to-peer links, over a
// transport that the test controls.

import Foundation
import Synchronization
import Testing
import TestSupport
@testable import AppleTalkCore

private struct LinkIsDown: Error {}

@Suite("Sockets for servers on any transport", .timeLimit(.minutes(1)))
struct AppleTalkSocketHostTests {
    private static let mac = AppleTalkAddress(network: 42, node: 7, socket: 130)

    private func makeHost(
        _ link: FakeLink, probe: Duration = .milliseconds(20), change: (inout AppleTalkSocketHost.Options) -> Void = { _ in }
    ) -> AppleTalkSocketHost {
        var options = AppleTalkSocketHost.Options()
        options.routerProbeTimeout = probe
        change(&options)
        return AppleTalkSocketHost(io: link, interface: "fake", options: options)
    }

    private func datagram(
        from source: AppleTalkAddress = mac, to destination: AppleTalkAddress, type: UInt8 = 3, _ payload: [UInt8] = [],
        linkSource: [UInt8]? = nil
    ) -> AppleTalkDatagram {
        AppleTalkDatagram(
            sourceNet: source.network, sourceNode: source.node, sourceSocket: source.socket,
            destinationNet: destination.network, destinationNode: destination.node, destinationSocket: destination.socket,
            protocolType: type, payload: Data(payload), linkSource: linkSource
        )
    }

    private func lookup(
        _ type: String, zone: String = "*", to network: UInt16, _ node: UInt8 = 0xFF, forwarded: Bool = false,
        linkSource: [UInt8]? = nil
    ) -> AppleTalkDatagram {
        var payload = NBPBuilder.lookupPacket(object: "=", type: type, zone: zone, id: 9, address: Self.mac)
        if forwarded { payload = NBPBuilder.rewriteFunction(payload, to: NBPConstants.fwdReq) ?? payload }
        return datagram(
            to: AppleTalkAddress(network: network, node: node, socket: NBPConstants.nisSocket),
            type: DDPConstants.protocolNBP, Array(payload), linkSource: linkSource
        )
    }

    /// The tuples of the next NBP reply after `count` earlier ones.
    private func reply(on link: FakeLink, after count: Int = 0) async throws -> (sent: FakeLink.Sent, tuples: [NBPTuple]) {
        #expect(await eventually { await link.sent(type: DDPConstants.protocolNBP).count > count })
        let sent = try #require(await link.sent(type: DDPConstants.protocolNBP).dropFirst(count).first)
        return (sent, NBPParser.parseLookupReply(sent.payload))
    }

    // MARK: Address

    @Test("A network number learned after the start is used in replies and in the socket's address")
    func lateNetworkNumber() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 0, node: 9, socket: 0))
        let host = makeHost(link)
        #expect(try await host.start().network == 0)
        let socket = try host.openSocket(200)
        try socket.registerNBPName(object: "Files", type: "AFPServer", zone: "*")
        #expect(socket.boundAddress == AppleTalkAddress(network: 0, node: 9, socket: 200))

        await link.become(network: 42, node: 9)
        link.deliver(lookup("AFPServer", to: 42))
        let first = try await reply(on: link).tuples
        #expect(first.map(\.network) == [42])
        #expect(first.map(\.node) == [9])
        #expect(first.map(\.socket) == [200])
        #expect(socket.boundAddress == AppleTalkAddress(network: 42, node: 9, socket: 200))

        // Datagrams for the new address arrive, and so do ones for another node (TashTalk can move).
        link.deliver(datagram(to: AppleTalkAddress(network: 42, node: 9, socket: 200), [1]))
        #expect(try await socket.readDDP()?.payload == Data([1]))
        await link.become(network: 42, node: 10)
        link.deliver(datagram(to: AppleTalkAddress(network: 42, node: 10, socket: 200), [2]))
        #expect(try await socket.readDDP()?.payload == Data([2]))
        #expect(host.address == AppleTalkAddress(network: 42, node: 10, socket: 0))
        await host.stop()
    }

    @Test("Lookups whose answers go to nobody do not hold up the others")
    func lookupsFromNowhere() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let host = makeHost(link)
        _ = try await host.start()
        let socket = try host.openSocket(200)
        try socket.registerNBPName(object: "Files", type: "AFPServer", zone: "*")
        await link.setSilent([99])
        // More than are answered at a time.
        let asking = NBPBuilder.lookupPacket(
            object: "=", type: "AFPServer", zone: "*", id: 9, address: AppleTalkAddress(network: 42, node: 99, socket: 130)
        )
        for _ in 0..<(3 * AnswerTasks.limit) {
            link.deliver(datagram(
                to: AppleTalkAddress(network: 42, node: 0xFF, socket: NBPConstants.nisSocket),
                type: DDPConstants.protocolNBP, Array(asking)
            ))
        }
        link.deliver(lookup("AFPServer", to: 42))
        let answer = try await reply(on: link)
        #expect(answer.sent.destination.node == Self.mac.node)
        #expect(answer.tuples.map(\.object) == ["Files"])
        await host.stop()
    }

    @Test("Without a network number the host asks for a router, with one it does not")
    func routerProbe() async throws {
        let unknown = FakeLink(address: AppleTalkAddress(network: 0, node: 9, socket: 0))
        let asking = makeHost(unknown, probe: .seconds(5))
        async let started = asking.start()
        #expect(await eventually { await !unknown.sent(type: RTMPConstants.requestProtocolType).isEmpty })
        // The router's RTMP Response: network 42, 8-bit node ID, node 1.
        let probe = try #require(await unknown.sent(type: RTMPConstants.requestProtocolType).first)
        unknown.deliver(datagram(
            from: AppleTalkAddress(network: 42, node: 1, socket: 1),
            to: AppleTalkAddress(network: 0, node: 9, socket: probe.socket),
            type: RTMPConstants.dataProtocolType, [0, 42, 8, 1]
        ))
        #expect(try await started.network == 42)
        #expect(asking.address?.network == 42)
        await asking.stop()

        let known = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let host = makeHost(known, probe: .seconds(30))
        #expect(try await host.start() == AppleTalkAddress(network: 42, node: 9, socket: 0))
        #expect(await known.sent.isEmpty)
        await host.stop()
    }

    @Test("Which datagrams are for this node", arguments: [
        // own network, source, destination, type, accepted
        (UInt16(42), (UInt16(42), UInt8(7)), (UInt16(42), UInt8(9), UInt8(200)), UInt8(3), true),
        (42, (42, 7), (0, 9, 200), 3, true),
        (42, (42, 7), (42, 8, 200), 3, false),
        // The same node number on another network, as a promiscuous interface sees it.
        (42, (42, 7), (43, 9, 200), 3, false),
        (0, (42, 7), (42, 9, 200), 3, true),
        // Broadcasts for any network of the cable.
        (42, (42, 7), (40, 255, 200), 3, true),
        // What this node sent itself.
        (42, (42, 9), (42, 255, 2), 2, false),
        (42, (0, 9), (0, 255, 2), 2, false),
        // The same node number behind a router is somebody else.
        (42, (50, 9), (42, 9, 200), 3, true),
        // Only name lookups are sent to node 0.
        (42, (42, 7), (42, 0, 2), 2, true),
        (0, (42, 7), (42, 0, 2), 2, true),
        (42, (42, 7), (43, 0, 2), 2, false),
        (42, (42, 7), (42, 0, 200), 3, false),
    ])
    func accepts(
        network: UInt16, source: (UInt16, UInt8), destination: (UInt16, UInt8, UInt8), type: UInt8, expected: Bool
    ) {
        let datagram = datagram(
            from: AppleTalkAddress(network: source.0, node: source.1, socket: 130),
            to: AppleTalkAddress(network: destination.0, node: destination.1, socket: destination.2), type: type
        )
        let local = AppleTalkAddress(network: network, node: 9, socket: 0)
        #expect(AppleTalkSocketHost.accepts(datagram, at: local) == expected)
    }

    // MARK: Sockets

    @Test("Each socket gets its own datagrams, and the rest are dropped")
    func routing() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let host = makeHost(link)
        try await host.start()
        let one = try host.openSocket(200), two = try host.openSocket()
        #expect(two.number == 128)
        #expect(host.boundSockets == [128, 200])
        #expect(throws: AppleTalkNodeError.socketInUse(200)) { try host.openSocket(200) }
        for number: UInt8 in [0, 1, 2, 4, 255] {
            #expect(throws: AppleTalkNodeError.invalidSocket(number)) { try host.openSocket(number) }
        }

        link.deliver(datagram(to: AppleTalkAddress(network: 42, node: 9, socket: 199), [0])) // Nobody's.
        link.deliver(datagram(from: AppleTalkAddress(network: 42, node: 9, socket: 200), to: one.boundAddress, [0])) // Ours.
        link.deliver(datagram(to: two.boundAddress, [2]))
        link.deliver(datagram(to: one.boundAddress, [1]))
        #expect(try await one.readDDP()?.payload == Data([1]))
        #expect(try await two.readDDP()?.payload == Data([2]))
        #expect(host.statistics == AppleTalkNode.Statistics(routed: 2, unbound: 1, filtered: 1, overflowed: 0))

        // A socket sends as itself, and answers straight to the hardware address.
        try await one.sendDDP(destination: Self.mac, sourceSocket: 99, protocolType: 3, payload: Data([5]))
        try await one.sendReply([Data([6]), Data([7])], to: Self.mac, from: 99, protocolType: 3, replyingTo: [1, 2, 3, 4, 5, 6])
        let sent = await link.sent
        #expect(sent.map(\.socket) == [200, 200, 200])
        #expect(sent.map(\.hardwareAddress) == [nil, [1, 2, 3, 4, 5, 6], [1, 2, 3, 4, 5, 6]])

        // A closed one gives back its number, but not at once for dynamic numbers.
        await two.close()
        await #expect(throws: AppleTalkIOError.deviceClosed) { try await two.readDDP() }
        await #expect(throws: AppleTalkIOError.deviceClosed) {
            try await two.sendDDP(destination: Self.mac, sourceSocket: 0, protocolType: 3, payload: Data())
        }
        #expect(try host.openSocket().number == 129)
        _ = try host.openSocket(128)
        await host.stop()
    }

    @Test("A slow reader loses its oldest datagrams and holds up nobody")
    func slowReader() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let host = makeHost(link)
        try await host.start()
        let slow = try host.openSocket(200, capacity: 2), other = try host.openSocket(201)
        for number: UInt8 in 1...4 { link.deliver(datagram(to: slow.boundAddress, [number])) }
        link.deliver(datagram(to: other.boundAddress, [9]))
        #expect(try await other.readDDP()?.payload == Data([9]))
        #expect(try await slow.readDDP()?.payload == Data([3]))
        #expect(slow.droppedDatagrams == 2)
        #expect(host.statistics.overflowed == 2)
        await host.stop()
    }

    @Test("A transport with one socket gives out that one")
    func singleSocket() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 130), localTalk: false, singleSocket: true)
        let host = makeHost(link)
        try await host.start()
        #expect(host.hasSingleSocket)
        let socket = try host.openSocket(200)
        #expect(socket.number == 130)
        #expect(throws: AppleTalkNodeError.noFreeSocket) { try host.openSocket() }
        link.deliver(datagram(to: AppleTalkAddress(network: 42, node: 9, socket: 130), [1]))
        #expect(try await socket.readDDP()?.payload == Data([1]))

        // The macOS helper reports a broadcast lookup as one for its own socket. Replies to the
        // server's own lookups come the same way and are for the server.
        try socket.registerNBPName(object: "Files", type: "AFPServer", zone: "*")
        let request = lookup("AFPServer", to: 42).payload
        link.deliver(datagram(to: socket.boundAddress, type: DDPConstants.protocolNBP, Array(request)))
        let answer = try await reply(on: link)
        #expect(answer.tuples.map(\.socket) == [130])
        link.deliver(datagram(to: socket.boundAddress, type: DDPConstants.protocolNBP, Array(answer.sent.payload)))
        #expect(try await socket.readDDP()?.payload == answer.sent.payload)

        // A router's lookup names the zone, which the helper has learned.
        await link.setZone("Lab")
        link.deliver(datagram(to: socket.boundAddress, type: DDPConstants.protocolNBP, Array(lookup("AFPServer", zone: "Attic", to: 42).payload)))
        link.deliver(datagram(to: socket.boundAddress, type: DDPConstants.protocolNBP, Array(lookup("AFPServer", zone: "Lab", to: 42).payload)))
        #expect(try await reply(on: link, after: 1).tuples.map(\.socket) == [130])
        try await Task.sleep(for: .milliseconds(50))
        #expect(await link.sent(type: DDPConstants.protocolNBP).count == 2) // None for the other zone.

        await socket.close()
        #expect(try host.openSocket().number == 130)
        await host.stop()
    }

    // MARK: Names

    @Test("Names of all sockets are answered, also for a lookup sent to a zone or forwarded by a router")
    func names() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0), localTalk: false)
        await link.setZone("Lab")
        let host = makeHost(link)
        try await host.start()
        let files = try host.openSocket(200), printer = try host.openSocket(201)
        try files.registerNBPName(object: "Files", type: "AFPServer", zone: "*")
        try files.registerNBPName(object: "Files", type: "AFPServer", zone: "*") // Again: no second one.
        try files.registerNBPName(object: "Files", type: "Workstation", zone: "")
        try printer.registerNBPName(object: "Laser", type: "LaserWriter", zone: "*")
        #expect(throws: AppleTalkNodeError.invalidName) {
            try files.registerNBPName(object: "", type: "AFPServer", zone: "*")
        }

        link.deliver(lookup("=", zone: "Lab", to: 42))
        let all = try await reply(on: link)
        #expect(all.sent.socket == NBPConstants.nisSocket)
        #expect(all.sent.destination == Self.mac)
        #expect(all.tuples.map(\.object) == ["Files", "Files", "Laser"])
        #expect(all.tuples.map(\.enumerator) == [0, 1, 0])
        #expect(all.tuples.map(\.socket) == [200, 200, 201])

        // To node 0 of the network, from a router; and straight to the asker's hardware address.
        link.deliver(lookup("LaserWriter", zone: "Lab", to: 42, 0, forwarded: true, linkSource: [6, 5, 4, 3, 2, 2]))
        let forwarded = try await reply(on: link, after: 1)
        #expect(forwarded.tuples.map(\.object) == ["Laser"])
        #expect(forwarded.sent.hardwareAddress == [6, 5, 4, 3, 2, 2])

        // Not this zone, and nothing by that name: silence. The one after them is answered.
        link.deliver(lookup("AFPServer", zone: "Office", to: 42))
        link.deliver(lookup("Nothing", to: 42))
        try files.replaceNBPNames([NBPName(object: "Boot", type: "Apple //gs")])
        #expect(throws: AppleTalkNodeError.invalidName) {
            try files.replaceNBPNames([NBPName(object: "Other", type: "x"), NBPName(object: "", type: "x")])
        }
        await printer.close()
        link.deliver(lookup("=", to: 42))
        #expect(try await reply(on: link, after: 2).tuples.map(\.object) == ["Boot"])
        #expect(throws: AppleTalkNodeError.closed) {
            try printer.registerNBPName(object: "Laser", type: "LaserWriter", zone: "*")
        }
        await host.stop()
    }

    @Test("A server can answer lookups with a function")
    func nameFunction() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let host = makeHost(link)
        try await host.start()
        let gateway = try host.openSocket(72)
        try gateway.answerNBPLookups { request in
            [NBPRegisteredName(object: "for \(request.type)", type: request.type, zone: "*", socket: 72)]
        }
        link.deliver(lookup("IPADDRESS", to: 42))
        #expect(try await reply(on: link).tuples.map(\.object) == ["for IPADDRESS"])
        try gateway.answerNBPLookups(with: nil)
        try gateway.registerNBPName(object: "10.0.0.1", type: "IPGATEWAY", zone: "*")
        link.deliver(lookup("IPADDRESS", to: 42))
        link.deliver(lookup("IPGATEWAY", to: 42))
        #expect(try await reply(on: link, after: 1).tuples.map(\.object) == ["10.0.0.1"])
        await host.stop()
    }

    @Test("Echo requests that the transport passes on are answered")
    func echo() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let host = makeHost(link)
        try await host.start()
        link.deliver(datagram(to: AppleTalkAddress(network: 42, node: 9, socket: 4), type: 4, [1, 0xAB]))
        #expect(await eventually { await !link.sent(type: 4).isEmpty })
        let sent = try #require(await link.sent(type: 4).first)
        #expect(sent.payload == Data([2, 0xAB]))
        #expect(sent.socket == 4)
        #expect(sent.destination == Self.mac)
        await host.stop()
    }

    // MARK: Errors, start and stop

    @Test("After read errors the pauses grow to a second, and reading goes on")
    func readErrors() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let clock = ManualSleep()
        let pauses = Mutex<[Duration]>([])
        let host = AppleTalkSocketHost(io: link, interface: "fake", options: AppleTalkSocketHost.Options()) { duration in
            pauses.withLock { $0.append(duration) }
            try await clock.sleep(duration)
        }
        try await host.start()
        let socket = try host.openSocket(200)
        #expect(await eventually { await link.reads == 1 })
        await link.failReads(with: Array(repeating: LinkIsDown(), count: 9))
        let expected = [20, 40, 80, 160, 320, 640, 1000, 1000, 1000].map { Duration.milliseconds($0) }
        for pause in expected { #expect(await clock.finish(pause)) }
        link.deliver(datagram(to: socket.boundAddress, [1]))
        #expect(try await socket.readDDP()?.payload == Data([1]))
        #expect(pauses.withLock { $0 } == expected)

        // A datagram ends the series: the next error starts with a short pause.
        #expect(await eventually { await link.reads == 11 })
        await link.failReads(with: [LinkIsDown()])
        #expect(await clock.finish(.milliseconds(20)))
        await host.stop()
    }

    @Test("When the transport closes, waiting servers notice, and the host can be started again")
    func transportCloses() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let host = makeHost(link)
        try await host.start()
        let socket = try host.openSocket(200)
        let read = Task { try await socket.readDDP() }
        #expect(await eventually { await link.reads == 1 })
        await link.failReads(with: [AppleTalkIOError.deviceNotOpen])
        await #expect(throws: AppleTalkIOError.deviceClosed) { _ = try await read.value }
        #expect(throws: AppleTalkNodeError.closed) { try host.openSocket() }
        await #expect(throws: AppleTalkNodeError.closed) { try await host.start() }
        #expect(await link.closes == 0)
        await host.stop()
        #expect(await link.closes == 1)

        try await host.start()
        #expect(host.boundSockets.isEmpty)
        _ = try host.openSocket(200)
        await host.stop()
        await host.stop()
        #expect(await link.opens == 2)
        #expect(await link.closes == 2)
    }

    @Test("Stopping ends the readers and closes only a transport that the host owns", arguments: [true, false])
    func stop(owned: Bool) async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let host = makeHost(link) { $0.ownsTransport = owned }
        try await host.start()
        let socket = try host.openSocket(200)
        let read = Task { try await socket.readDDP() }
        await host.stop()
        await #expect(throws: AppleTalkIOError.deviceClosed) { _ = try await read.value }
        #expect(host.address == nil)
        #expect(await link.opens == (owned ? 1 : 0))
        #expect(await link.closes == (owned ? 1 : 0))
    }

    @Test("Stopping during the start cancels it and closes the transport before it returns")
    func stopDuringStart() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        await link.holdOpen()
        let host = makeHost(link)
        let first = Task { try await host.start() }
        #expect(await eventually { await link.isOpening })
        let second = Task { try await host.start() }
        let stopped = Task { await host.stop() }
        try await Task.sleep(for: .milliseconds(20))
        await link.finishOpen()
        await stopped.value
        #expect(await link.closes == 1)
        await #expect(throws: CancellationError.self) { try await first.value }
        // The second one shared the attempt, or came after the end of it.
        if (try? await second.value) != nil { await host.stop() }
        #expect(host.address == nil)
    }

    @Test("A start that fails closes the transport and can be repeated")
    func failedStart() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 0, node: 9, socket: 0))
        let host = makeHost(link, probe: .seconds(30))
        let start = Task { try await host.start() }
        #expect(await eventually { await !link.sent.isEmpty })
        start.cancel() // While it waits for a router.
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(await link.closes == 1)
        await link.become(network: 42, node: 9)
        #expect(try await host.start().network == 42)
        await host.stop()
    }
}

@Suite("Names table and socket numbers")
struct NodeTableTests {
    @Test("A node on Ethernet can replace names and answer with a function, like the host")
    func nodeSocket() async throws {
        let node = VirtualEthernet().node(1)
        let source: any AppleTalkSocketSource = node
        let socket = try await source.bindSocket(200)
        #expect(!source.hasSingleSocket)
        #expect(socket.boundAddress.socket == 200)
        try socket.registerNBPName(object: "Old", type: "Test", zone: "*")
        try socket.replaceNBPNames([NBPName(object: "New", type: "Test")])
        #expect(node.localMatches(object: "=", type: "Test", zone: "*").map(\.object) == ["New"])
        try socket.answerNBPLookups { request in
            [NBPRegisteredName(object: "Any", type: request.type, zone: "*", socket: 200)]
        }
        #expect(node.localMatches(object: "=", type: "Test", zone: "*").map(\.object) == ["New", "Any"])
        await socket.close()
        #expect(node.localMatches(object: "=", type: "Test", zone: "*").isEmpty)
        node.close()
    }

    @Test("Dynamic numbers are used in turn, and none is found when all are taken")
    func dynamicNumbers() {
        var numbers = DynamicSocketNumbers()
        #expect(numbers.take { _ in true } == 128)
        #expect(numbers.take { $0 != 129 } == 130)
        for expected in UInt8(131)...254 { #expect(numbers.take { _ in true } == expected) }
        #expect(numbers.take { _ in true } == 128)
        #expect(numbers.take { $0 == 128 } == 128)
        #expect(numbers.take { _ in false } == nil)
    }

    @Test("The table takes 256 names per socket and no more than its limit")
    func limits() throws {
        var table = NBPNameTable(limit: 300)
        for number in 0..<256 { try table.register(NBPName(object: "\(number)", type: "x"), socket: 200) }
        #expect(throws: AppleTalkNodeError.limitReached) { try table.register(NBPName(object: "more", type: "x"), socket: 200) }
        for number in 0..<44 { try table.register(NBPName(object: "\(number)", type: "x"), socket: 201) }
        #expect(throws: AppleTalkNodeError.limitReached) { try table.register(NBPName(object: "more", type: "x"), socket: 202) }
        table.removeAll(socket: 200)
        try table.register(NBPName(object: "more", type: "x"), socket: 202)
    }

    @Test("Single-socket DDP filter isolates two bindings on socket 250 at different nodes while passing broadcasts")
    func singleSocketFilterIsolatesUnicastAcrossNodes() {
        let serverA = AppleTalkAddress(network: 65280, node: 10, socket: 250)
        let serverB = AppleTalkAddress(network: 65280, node: 20, socket: 250)

        // Unicast AFP/ASP packet to serverA (65280.10.250): ONLY serverA accepts it.
        let toA = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 5, sourceSocket: 130,
            destinationNet: 65280, destinationNode: 10, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: Data([0x40, 0x04])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(toA, at: serverA) == true)
        #expect(AppleTalkSocketHost.acceptsSingleSocket(toA, at: serverB) == false)

        // Unicast AFP/ASP packet to serverB (65280.20.250): ONLY serverB accepts it.
        let toB = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 5, sourceSocket: 130,
            destinationNet: 65280, destinationNode: 20, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: Data([0x40, 0x04])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(toB, at: serverA) == false)
        #expect(AppleTalkSocketHost.acceptsSingleSocket(toB, at: serverB) == true)

        // Unicast with destination network 0 ("this network") still matches by node + socket.
        let toAThisNet = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 5, sourceSocket: 130,
            destinationNet: 0, destinationNode: 10, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: Data([0x40, 0x04])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(toAThisNet, at: serverA) == true)
        #expect(AppleTalkSocketHost.acceptsSingleSocket(toAThisNet, at: serverB) == false)

        // Unicast to the same node & socket on a DIFFERENT network is rejected.
        let wrongNet = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 5, sourceSocket: 130,
            destinationNet: 100, destinationNode: 10, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: Data([0x40, 0x04])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(wrongNet, at: serverA) == false)

        // Unicast to the same node & network on a DIFFERENT socket is rejected.
        let wrongSocket = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 5, sourceSocket: 130,
            destinationNet: 65280, destinationNode: 10, destinationSocket: 3,
            protocolType: DDPConstants.protocolATP, payload: Data([0x40, 0x04])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(wrongSocket, at: serverA) == false)

        // Broadcast NBP lookup (destNode == 0xFF, NIS socket 2) is accepted by BOTH bindings.
        let broadcastNBP = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 5, sourceSocket: 0x20,
            destinationNet: 0, destinationNode: 0xFF, destinationSocket: NBPConstants.nisSocket,
            protocolType: DDPConstants.protocolNBP, payload: Data([0x21, 0x01])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(broadcastNBP, at: serverA) == true)
        #expect(AppleTalkSocketHost.acceptsSingleSocket(broadcastNBP, at: serverB) == true)

        // Broadcast to our own bound socket (250) is accepted, while broadcast to an unrelated
        // socket (e.g., ATP socket 200) is rejected so unrelated broadcast traffic never leaks in.
        let broadcastBoundSocket = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 5, sourceSocket: 130,
            destinationNet: 0, destinationNode: 0xFF, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: Data([0x40, 0x01])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(broadcastBoundSocket, at: serverA) == true)
        let broadcastOtherSocket = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 5, sourceSocket: 130,
            destinationNet: 0, destinationNode: 0xFF, destinationSocket: 200,
            protocolType: DDPConstants.protocolATP, payload: Data([0x40, 0x01])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(broadcastOtherSocket, at: serverA) == false)
        #expect(AppleTalkSocketHost.acceptsSingleSocket(broadcastOtherSocket, at: serverB) == false)

        // RTMP Data broadcast (socket 1, DDP protocol type 1) is accepted by a socket-32 Chooser
        // binding so its 50-second router aging timer keeps refreshing, while RTMP Request (type 5)
        // and unrelated socket broadcasts remain rejected.
        let chooserClient = AppleTalkAddress(network: 65280, node: 30, socket: 32)
        let broadcastRTMPData = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 1, sourceSocket: RTMPConstants.socket,
            destinationNet: 0, destinationNode: 0xFF, destinationSocket: RTMPConstants.socket,
            protocolType: RTMPConstants.dataProtocolType, payload: Data([0xFF, 0x00, 0x08, 0x01])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(broadcastRTMPData, at: chooserClient) == true)
        let broadcastRTMPRequest = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 5, sourceSocket: 130,
            destinationNet: 0, destinationNode: 0xFF, destinationSocket: RTMPConstants.socket,
            protocolType: RTMPConstants.requestProtocolType, payload: Data([RTMPConstants.requestFunction])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(broadcastRTMPRequest, at: chooserClient) == false)
        #expect(AppleTalkSocketHost.acceptsSingleSocket(broadcastOtherSocket, at: chooserClient) == false)

        // Unicast NBP Confirm (LkUp) addressed directly to serverA's NIS socket 2 (Inside AppleTalk
        // Ch. 7 pp. 7-8–7-9) is accepted ONLY by serverA; wrong node/network or non-NBP is rejected.
        let unicastConfirmToA = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 5, sourceSocket: 0x20,
            destinationNet: 65280, destinationNode: 10, destinationSocket: NBPConstants.nisSocket,
            protocolType: DDPConstants.protocolNBP, payload: Data([0x21, 0x01])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(unicastConfirmToA, at: serverA) == true)
        #expect(AppleTalkSocketHost.acceptsSingleSocket(unicastConfirmToA, at: serverB) == false)

        let unicastConfirmWrongNet = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 5, sourceSocket: 0x20,
            destinationNet: 100, destinationNode: 10, destinationSocket: NBPConstants.nisSocket,
            protocolType: DDPConstants.protocolNBP, payload: Data([0x21, 0x01])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(unicastConfirmWrongNet, at: serverA) == false)

        let nonNBPToSocket2 = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 5, sourceSocket: 130,
            destinationNet: 65280, destinationNode: 10, destinationSocket: NBPConstants.nisSocket,
            protocolType: DDPConstants.protocolATP, payload: Data([0x40, 0x01])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(nonNBPToSocket2, at: serverA) == false)

        // Routed NBP FwdReq (destNet == 65280, destNode == 0, NIS socket 2) is accepted by BOTH.
        let fwdReqNBP = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 1, sourceSocket: NBPConstants.nisSocket,
            destinationNet: 65280, destinationNode: 0, destinationSocket: NBPConstants.nisSocket,
            protocolType: DDPConstants.protocolNBP, payload: Data([0x41, 0x01])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(fwdReqNBP, at: serverA) == true)
        #expect(AppleTalkSocketHost.acceptsSingleSocket(fwdReqNBP, at: serverB) == true)

        // Self-originated packet is rejected by its sender but visible to other bindings.
        let selfEcho = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 10, sourceSocket: 250,
            destinationNet: 0, destinationNode: 0xFF, destinationSocket: NBPConstants.nisSocket,
            protocolType: DDPConstants.protocolNBP, payload: Data([0x21, 0x01])
        )
        #expect(AppleTalkSocketHost.acceptsSingleSocket(selfEcho, at: serverA) == false)
        #expect(AppleTalkSocketHost.acceptsSingleSocket(selfEcho, at: serverB) == true)
    }
}
