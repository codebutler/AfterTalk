// AppleTalkNodeTests.swift
// AppleTalkCoreTests
//
// The node's DDP socket table: routing by destination socket, dropping what
// is not ours, bounded queues, dynamic socket allocation, intranode delivery
// and the node's own NBP process.

import Foundation
import Testing
@testable import AppleTalkCore

/// A switch for nodes: unicast by destination MAC, multicast to every other port.
final class NodeTestSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], device: QueuedFrameDevice)] = []
    private(set) var frames = 0

    func node(_ last: UInt8, limits: AppleTalkNode.Limits = .init()) -> AppleTalkNode {
        let mac: [UInt8] = [0x02, 0, 0, 0, 0, last]
        let device = QueuedFrameDevice { [weak self] frame in self?.forward(frame, from: mac) }
        lock.withLock { ports.append((mac, device)) }
        return AppleTalkNode(device: device, mac: mac, limits: limits)
    }

    /// A frame from outside every port (a station not modelled here).
    func inject(_ frame: Data) {
        forward(frame, from: [0x02, 0, 0, 0, 0, 0xFE])
    }

    private func forward(_ frame: Data, from source: [UInt8]) {
        guard frame.count >= 14 else { return }
        let destination = Array(frame.prefix(6))
        let multicast = destination[0] & 0x01 != 0
        let targets = lock.withLock {
            frames += 1
            return ports.filter { $0.mac != source && (multicast || $0.mac == destination) }
        }
        for port in targets { port.device.deliver(frame) }
    }
}

private func datagram(to address: AppleTalkAddress, from source: AppleTalkAddress, type: UInt8 = 3, payload: [UInt8] = [1]) -> AppleTalkDatagram {
    AppleTalkDatagram(
        sourceNet: source.network, sourceNode: source.node, sourceSocket: source.socket,
        destinationNet: address.network, destinationNode: address.node, destinationSocket: address.socket,
        protocolType: type, payload: Data(payload)
    )
}

private func read(_ socket: AppleTalkSocket, within limit: Duration = .seconds(2)) async throws -> AppleTalkDatagram? {
    try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
        group.addTask { try await socket.readDDP() }
        group.addTask { try await Task.sleep(for: limit); return nil }
        let first = try await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

@Suite("AppleTalk node socket table", .timeLimit(.minutes(1)))
struct AppleTalkNodeTests {
    @Test func routingDecisions() {
        let local = AppleTalkAddress(network: 0xFF00, node: 7, socket: 0)
        let peer = AppleTalkAddress(network: 0xFF00, node: 9, socket: 200)
        #expect(AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0xFF00, node: 7, socket: 130), from: peer), at: local))
        #expect(AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0, node: 0xFF, socket: 2), from: peer), at: local))
        #expect(AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0, node: 7, socket: 130), from: peer), at: local))
        // Another node, another network.
        #expect(!AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0xFF00, node: 8, socket: 130), from: peer), at: local))
        #expect(!AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0x1234, node: 7, socket: 130), from: peer), at: local))
        // Anything from the wire claiming our node, on any network (0 is
        // "this network"; the node knows no other): echo or impersonation.
        // No sender is node 0 (unknown) or 255 (broadcast).
        for node: UInt8 in [0, 0xFF] {
            #expect(!AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0xFF00, node: 7, socket: 130), from: .init(network: 0, node: node, socket: 9)), at: local))
        }
        #expect(NBPNameMatcher.fitted(String(repeating: "é", count: 20)) == String(repeating: "é", count: 16))
        #expect(NBPNameMatcher.fitted("Short") == "Short")
        for network: UInt16 in [0xFF00, 0, 0xFF01, 0x1234] {
            let claimsUs = AppleTalkAddress(network: network, node: 7, socket: 250)
            #expect(!AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0, node: 0xFF, socket: 2), from: claimsUs), at: local))
            #expect(!AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0xFF00, node: 7, socket: 130), from: claimsUs), at: local))
        }
        // Sockets: the node's services only for their own protocol.
        #expect(AppleTalkNodeRouting.destination(of: datagram(to: .init(network: 0, node: 7, socket: 2), from: peer, type: 2)) == .services)
        #expect(AppleTalkNodeRouting.destination(of: datagram(to: .init(network: 0, node: 7, socket: 2), from: peer, type: 3)) == .drop)
        #expect(AppleTalkNodeRouting.destination(of: datagram(to: .init(network: 0, node: 7, socket: 4), from: peer, type: 4)) == .services)
        #expect(AppleTalkNodeRouting.destination(of: datagram(to: .init(network: 0, node: 7, socket: 0), from: peer)) == .drop)
        #expect(AppleTalkNodeRouting.destination(of: datagram(to: .init(network: 0, node: 7, socket: 255), from: peer)) == .drop)
        #expect(AppleTalkNodeRouting.destination(of: datagram(to: .init(network: 0, node: 7, socket: 250), from: peer)) == .socket(250))
    }

    @Test func routesBySocketAndDropsUnbound() async throws {
        let lan = NodeTestSwitch()
        let a = lan.node(1), b = lan.node(2)
        defer { a.close(); b.close() }
        let sender = try await a.openSocket()
        let first = try await b.openSocket(200)
        let second = try await b.openSocket(201)
        let bAddress = try #require(b.address)
        let to = { (socket: UInt8) in AppleTalkAddress(network: bAddress.network, node: bAddress.node, socket: socket) }

        try await sender.sendDDP(destination: to(201), sourceSocket: 99, protocolType: 3, payload: Data([0xB]))
        try await sender.sendDDP(destination: to(200), sourceSocket: 99, protocolType: 3, payload: Data([0xA]))
        try await sender.sendDDP(destination: to(202), sourceSocket: 99, protocolType: 3, payload: Data([0xC]))
        let gotA = try #require(try await read(first))
        let gotB = try #require(try await read(second))
        #expect(gotA.payload == Data([0xA]))
        #expect(gotB.payload == Data([0xB]))
        // A socket sends as itself, whatever source socket the caller names.
        #expect(gotA.sourceSocket == sender.number)
        try await Task.sleep(for: .milliseconds(50))
        #expect(b.statistics.unbound == 1)
        #expect(try await read(first, within: .milliseconds(50)) == nil)
    }

    @Test func boundedQueueDropsOldest() async throws {
        let lan = NodeTestSwitch()
        let node = lan.node(1)
        defer { node.close() }
        let socket = try await node.openSocket(150, capacity: 4)
        let local = try #require(node.address)
        let peer = AppleTalkAddress(network: local.network, node: local.node &+ 1, socket: 9)
        for value in UInt8(0)..<10 {
            node.route(datagram(to: socket.address, from: peer, payload: [value]), fromWire: true)
        }
        #expect(socket.droppedDatagrams == 6)
        #expect(node.statistics.overflowed == 6)
        var values: [UInt8] = []
        for _ in 0..<4 { values.append(try #require(try await read(socket)).payload.first ?? 0) }
        #expect(values == [6, 7, 8, 9])
    }

    @Test func slowReaderDoesNotStarveOthers() async throws {
        let lan = NodeTestSwitch()
        let node = lan.node(1)
        defer { node.close() }
        let dead = try await node.openSocket(150, capacity: 8)
        let live = try await node.openSocket(151, capacity: 8)
        let local = try #require(node.address)
        let peer = AppleTalkAddress(network: local.network, node: local.node &+ 1, socket: 9)
        for value in 0..<1000 {
            node.route(datagram(to: dead.address, from: peer, payload: [UInt8(value & 0xFF)]), fromWire: true)
        }
        node.route(datagram(to: live.address, from: peer, payload: [42]), fromWire: true)
        #expect(try await read(live)?.payload == Data([42]))
        #expect(dead.droppedDatagrams == 992)
    }

    @Test func dynamicSocketsAllocateExhaustAndRelease() async throws {
        let lan = NodeTestSwitch()
        let node = lan.node(1)
        defer { node.close() }
        var opened: [AppleTalkSocket] = []
        for _ in AppleTalkNode.dynamicSockets {
            opened.append(try await node.openSocket())
        }
        #expect(opened.map(\.number) == Array(AppleTalkNode.dynamicSockets))
        await #expect(throws: AppleTalkNodeError.noFreeSocket) { try await node.openSocket() }
        await #expect(throws: AppleTalkNodeError.socketInUse(200)) { try await node.openSocket(200) }
        for number: UInt8 in [0, 2, 4, 255] {
            await #expect(throws: AppleTalkNodeError.invalidSocket(number)) { try await node.openSocket(number) }
        }
        await opened[10].close()
        await opened[10].close()  // idempotent
        let reused = try await node.openSocket()
        #expect(reused.number == opened[10].number)
        // A closed socket's reads and sends fail at once.
        await #expect(throws: AppleTalkIOError.deviceClosed) { try await opened[10].readDDP() }
        await #expect(throws: AppleTalkIOError.deviceClosed) {
            try await opened[10].sendDDP(destination: reused.address, sourceSocket: 0, protocolType: 3, payload: Data())
        }
    }

    @Test func releasedNumberIsNotReusedAtOnce() async throws {
        let lan = NodeTestSwitch()
        let node = lan.node(1)
        defer { node.close() }
        let first = try await node.openSocket()
        await first.close()
        let second = try await node.openSocket()
        #expect(second.number != first.number)
    }

    @Test func intranodeDeliveryStaysOffTheWire() async throws {
        let lan = NodeTestSwitch()
        let node = lan.node(1)
        defer { node.close() }
        let a = try await node.openSocket()
        let b = try await node.openSocket()
        let before = lan.frames
        try await a.sendDDP(destination: b.address, sourceSocket: 0, protocolType: 3, payload: Data([5]))
        let got = try #require(try await read(b))
        #expect(got.payload == Data([5]))
        #expect(got.sourceSocket == a.number)
        #expect(lan.frames == before)
    }

    @Test func nbpLookupFindsRemoteAndOwnNames() async throws {
        let lan = NodeTestSwitch()
        let a = lan.node(1), b = lan.node(2), c = lan.node(3)
        defer { a.close(); b.close(); c.close() }
        let alpha = try await a.openSocket(250)
        try alpha.registerNBPName(object: "Alpha", type: "AFPServer", zone: "*")
        let beta = try await b.openSocket(250)
        try beta.registerNBPName(object: "Beta", type: "AFPServer", zone: "*")
        let gamma = try await c.openSocket(250)
        try gamma.registerNBPName(object: "Gamma", type: "AFPServer", zone: "*")

        // Two lookups at once from one node: each gets its own NBP id.
        async let first = c.lookup(type: "AFPServer", timeout: .milliseconds(400), interval: .milliseconds(100))
        async let second = c.lookup(type: "AFPServer", timeout: .milliseconds(400), interval: .milliseconds(100))
        let (one, two) = try await (first, second)
        #expect(one.map(\.object) == ["Alpha", "Beta", "Gamma"])
        #expect(two.map(\.object) == ["Alpha", "Beta", "Gamma"])
        #expect(one.first { $0.object == "Gamma" }?.node == c.address?.node)

        // Closing the socket withdraws its name.
        await beta.close()
        let after = try await c.lookup(type: "AFPServer", timeout: .milliseconds(300), interval: .milliseconds(100))
        #expect(after.map(\.object) == ["Alpha", "Gamma"])
        #expect(throws: AppleTalkNodeError.invalidName) {
            try alpha.registerNBPName(object: String(repeating: "x", count: 33), type: "AFPServer", zone: "*")
        }
    }

    @Test func echoesAEP() async throws {
        let lan = NodeTestSwitch()
        let a = lan.node(1), b = lan.node(2)
        defer { a.close(); b.close() }
        let socket = try await a.openSocket()
        _ = try await b.start()
        let bAddress = try #require(b.address)
        try await socket.sendDDP(
            destination: AppleTalkAddress(network: bAddress.network, node: bAddress.node, socket: 4),
            sourceSocket: 0, protocolType: 4, payload: Data([1, 0xAB])
        )
        let reply = try #require(try await read(socket))
        #expect(reply.payload == Data([2, 0xAB]))
        #expect(reply.sourceSocket == 4)
    }

    @Test func aarpProbeDoesNotRedirectTraffic() async throws {
        let lan = NodeTestSwitch()
        let a = lan.node(1), c = lan.node(3)
        defer { a.close(); c.close() }
        let sender = try await a.openSocket()
        let receiver = try await c.openSocket()
        // A learns C's MAC.
        try await sender.sendDDP(destination: receiver.address, sourceSocket: 0, protocolType: 3, payload: Data([1]))
        #expect(try await read(receiver)?.payload == Data([1]))
        // A newcomer probes C's node number (as address acquisition does).
        let stranger = MacAddress(bytes: [0x02, 0, 0, 0, 0, 0x99])
        let proto = [UInt8(0), UInt8(receiver.address.network >> 8), UInt8(receiver.address.network & 0xFF), receiver.address.node]
        let probe = EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac, source: stranger,
            payload: AARPHelper.buildProbe(sourceMac: stranger, sourceProto: proto)
        )
        lan.inject(probe)
        try await Task.sleep(for: .milliseconds(50))
        // A's next datagram still reaches C (it asks again, C answers).
        try await sender.sendDDP(destination: receiver.address, sourceSocket: 0, protocolType: 3, payload: Data([2]))
        #expect(try await read(receiver)?.payload == Data([2]))
    }

    @Test func wireCannotImpersonateThisNode() async throws {
        let lan = NodeTestSwitch()
        let node = lan.node(1)
        defer { node.close() }
        let a = try await node.openSocket()
        let b = try await node.openSocket()
        // From the wire, claiming to be socket a on our node: network 0, ours.
        for network in [UInt16(0), a.address.network] {
            node.route(datagram(to: b.address, from: AppleTalkAddress(network: network, node: a.address.node, socket: a.number), payload: [9]), fromWire: true)
        }
        #expect(node.statistics.filtered == 2)
        #expect(try await read(b, within: .milliseconds(50)) == nil)
        // The same datagram through intranode delivery arrives.
        try await a.sendDDP(destination: b.address, sourceSocket: 0, protocolType: 3, payload: Data([10]))
        #expect(try await read(b)?.payload == Data([10]))
    }

    @Test func aarpCannotRebindMappings() async throws {
        let lan = NodeTestSwitch()
        let a = lan.node(1), c = lan.node(3)
        defer { a.close(); c.close() }
        let sender = try await a.openSocket()
        let receiver = try await c.openSocket()
        try await sender.sendDDP(destination: receiver.address, sourceSocket: 0, protocolType: 3, payload: Data([1]))
        #expect(try await read(receiver)?.payload == Data([1]))
        let stranger = MacAddress(bytes: [0x02, 0, 0, 0, 0, 0x99])
        let aAddress = try #require(a.address)
        let cProto = [UInt8(0), UInt8(receiver.address.network >> 8), UInt8(receiver.address.network & 0xFF), receiver.address.node]
        let aProto = [UInt8(0), UInt8(aAddress.network >> 8), UInt8(aAddress.network & 0xFF), aAddress.node]
        // Unsolicited Responses and gleanable Requests claiming C's address
        // (and with network 0), and one claiming A's own address.
        for proto in [cProto, [0, 0, 0, receiver.address.node], aProto] {
            lan.inject(EtherTalkFramer.buildAARPFrame(
                destination: EtherTalkConstants.broadcastMac, source: stranger,
                payload: AARPHelper.buildResponse(sourceMac: stranger, sourceProto: proto, targetMac: stranger, targetProto: proto)
            ))
            lan.inject(EtherTalkFramer.buildAARPFrame(
                destination: EtherTalkConstants.broadcastMac, source: stranger,
                payload: AARPHelper.buildRequest(sourceMac: stranger, sourceProto: proto, targetProto: aProto)
            ))
        }
        try await Task.sleep(for: .milliseconds(50))
        try await sender.sendDDP(destination: receiver.address, sourceSocket: 0, protocolType: 3, payload: Data([2]))
        #expect(try await read(receiver)?.payload == Data([2]))
        // The learning rules directly: a Response replaces an entry only
        // while we ask for that address; a Request only fills an empty one.
        let service = LocalAppleTalkService(device: QueuedFrameDevice { _ in }, mac: [0x02, 0, 0, 0, 0, 0x01])
        try await service.setLocalAddress(network: 0xFF00, node: 1)
        let peer = AppleTalkAddress(network: 0xFF00, node: 5, socket: 0)
        let genuine = MacAddress(bytes: [0x02, 0, 0, 0, 0, 0x05])
        await service.learn(1, address: peer, mac: genuine)
        await service.learn(2, address: peer, mac: stranger)
        await service.learn(1, address: peer, mac: stranger)
        #expect(try await service.resolveMACAddress(for: peer, timeoutSeconds: 0) == "02:00:00:00:00:05")
        await service.learn(2, address: AppleTalkAddress(network: 0, node: 1, socket: 0), mac: stranger)
        await service.learn(1, address: AppleTalkAddress(network: 0xFF00, node: 1, socket: 0), mac: stranger)
        #expect(try await service.resolveMACAddress(for: AppleTalkAddress(network: 0xFF00, node: 1, socket: 0), timeoutSeconds: 0) == nil)
    }

    @Test func closeFailsReadersAndStopsRouting() async throws {
        let lan = NodeTestSwitch()
        let node = lan.node(1)
        let socket = try await node.openSocket()
        let reader = Task { try await socket.readDDP() }
        try await Task.sleep(for: .milliseconds(20))
        node.close()
        await #expect(throws: AppleTalkIOError.deviceClosed) { try await reader.value }
        await #expect(throws: AppleTalkNodeError.closed) { try await node.openSocket() }
        #expect(node.boundSockets.isEmpty)
    }
}
