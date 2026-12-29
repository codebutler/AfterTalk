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
        var effectiveLimits = limits
        if effectiveLimits.aarpProbeIntervalSeconds == AppleTalkAddressAcquirer.defaultProbeIntervalSeconds {
            effectiveLimits.aarpProbeIntervalSeconds = 0.005
        }
        return AppleTalkNode(device: device, mac: mac, limits: effectiveLimits)
    }

    /// A raw port: frames for `mac` (and multicast) queue on the returned
    /// device until read.
    func port(_ mac: [UInt8]) -> QueuedFrameDevice {
        let device = QueuedFrameDevice { [weak self] frame in self?.forward(frame, from: mac) }
        lock.withLock { ports.append((mac, device)) }
        return device
    }

    /// A frame from outside every port (a station not modelled here).
    func inject(_ frame: Data) {
        forward(frame, from: [0x02, 0, 0, 0, 0, 0xFE])
    }

    /// A whole frame sent from the port with MAC `source`.
    func inject(frameFrom source: [UInt8], frame: Data) {
        forward(frame, from: source)
    }

    /// A DDP frame from `source`'s MAC to `destination`'s.
    func inject(frameFrom source: [UInt8], to destination: [UInt8], ddp: Data) {
        forward(EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: destination), source: MacAddress(bytes: source), payload: ddp
        ), from: source)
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

private func read(_ socket: AppleTalkSocket, within limit: Duration = .seconds(5)) async throws -> AppleTalkDatagram? {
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
        for network: UInt16 in [0xFF00, 0] {
            let claimsUs = AppleTalkAddress(network: network, node: 7, socket: 250)
            #expect(!AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0, node: 0xFF, socket: 2), from: claimsUs), at: local))
            #expect(!AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0xFF00, node: 7, socket: 130), from: claimsUs), at: local))
        }
        // Distinct Phase 2 startup network (0xFF01 != 0xFF00) sharing node ID 7 is a valid separate peer.
        let otherStartupPeer = AppleTalkAddress(network: 0xFF01, node: 7, socket: 250)
        #expect(AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0, node: 0xFF, socket: 2), from: otherStartupPeer), at: local))
        #expect(AppleTalkNodeRouting.accepts(datagram(to: .init(network: 0xFF00, node: 7, socket: 130), from: otherStartupPeer), at: local))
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
        let unboundDeadline = ContinuousClock.now + .seconds(2)
        while b.statistics.unbound < 1 && ContinuousClock.now < unboundDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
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
        async let first = c.lookup(type: "AFPServer", timeout: .milliseconds(1500), interval: .milliseconds(200))
        async let second = c.lookup(type: "AFPServer", timeout: .milliseconds(1500), interval: .milliseconds(200))
        let (one, two) = try await (first, second)
        #expect(one.map(\.object) == ["Alpha", "Beta", "Gamma"])
        #expect(two.map(\.object) == ["Alpha", "Beta", "Gamma"])
        #expect(one.first { $0.object == "Gamma" }?.node == c.address?.node)

        // Closing the socket withdraws its name.
        await beta.close()
        let after = try await c.lookup(type: "AFPServer", timeout: .milliseconds(1200), interval: .milliseconds(200))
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

    // MARK: AARP table aging and a newcomer probing a live address
    //
    // The reported sequence: a Mac (A) talks to the server station (S). A
    // new Mac boots from the same disk state and AARP-probes A's node number
    // before settling on another. S must keep sending to A's MAC.

    private static let macA1: [UInt8] = [0xB2, 0xEB, 0xF7, 0x86, 0x2B, 0x11]
    private static let macA2: [UInt8] = [0xB2, 0xEB, 0xF7, 0x86, 0x2B, 0x99]
    private static let macD: [UInt8] = [0xB2, 0xC2, 0x99, 0xDD, 0xC5, 0x14]

    private func probe(_ address: AppleTalkAddress, from mac: [UInt8]) -> Data {
        let proto = [UInt8(0), UInt8(address.network >> 8), UInt8(address.network & 0xFF), address.node]
        let source = MacAddress(bytes: mac)
        return EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac, source: source,
            payload: AARPHelper.buildProbe(sourceMac: source, sourceProto: proto)
        )
    }

    /// DDP frames in `frames` (parsed), skipping AARP.
    private func datagrams(_ frames: [Data]) -> [DDPDatagram] {
        frames.compactMap { frame in
            guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk else { return nil }
            return DDPHelper.parse(parsed.payload)
        }
    }

    /// A Mac at a fixed node (as after its own acquisition): answers AARP
    /// for itself, sends and reads DDP.
    private func mac(_ lan: NodeTestSwitch, _ hw: [UInt8], node: UInt8) async throws -> LocalAppleTalkService {
        let mac = LocalAppleTalkService(device: lan.port(hw), mac: hw)
        try await mac.setLocalAddress(network: 0xFF00, node: node)
        return mac
    }

    @Test func probeForALiveAddressDoesNotDisplaceIt() async throws {
        let lan = NodeTestSwitch()
        let server = lan.node(1)
        defer { server.close() }
        let sls = try await server.openSocket(250)
        let serverAddress = try #require(server.address)
        let a = try await mac(lan, Self.macA1, node: serverAddress.node == 1 ? 2 : 1)
        let aAddress = AppleTalkAddress(network: 0xFF00, node: serverAddress.node == 1 ? 2 : 1, socket: 0xFD)
        let d = lan.port(Self.macD)

        // A and S talk.
        try await a.sendDDP(destination: sls.address, sourceSocket: 0xFD, protocolType: 3, payload: Data([1]))
        #expect(try await read(sls)?.payload == Data([1]))
        async let got2 = a.readDDP(until: .now + .seconds(5))  // a Mac answers AARP while it listens
        try await sls.sendDDP(destination: aAddress, sourceSocket: 0, protocolType: 3, payload: Data([2]))
        #expect(try await got2?.payload == Data([2]))

        // The newcomer probes A's address ten times (A defends it), then
        // settles elsewhere.
        for _ in 0..<10 { lan.inject(probe(aAddress, from: Self.macD)) }
        try await Task.sleep(for: .milliseconds(50))
        _ = try d.readFrames()

        // Past the reply window, so the table (not the last sender) decides.
        try await Task.sleep(for: .milliseconds(50))
        async let got3 = a.readDDP(until: .now + .seconds(5))  // a Mac answers AARP while it listens
        try await sls.sendDDP(destination: aAddress, sourceSocket: 0, protocolType: 3, payload: Data([3]))
        #expect(try await got3?.payload == Data([3]))
        #expect(datagrams(try d.readFrames()).isEmpty, "a datagram for A went to the newcomer")

        // A's next lookup-style request is answered at A's MAC.
        try await a.sendDDP(destination: sls.address, sourceSocket: 0xFD, protocolType: 3, payload: Data([4]))
        #expect(try await read(sls)?.payload == Data([4]))
        async let got5 = a.readDDP(until: .now + .seconds(5))  // a Mac answers AARP while it listens
        try await sls.sendDDP(destination: aAddress, sourceSocket: 0, protocolType: 3, payload: Data([5]))
        #expect(try await got5?.payload == Data([5]))
        #expect(datagrams(try d.readFrames()).isEmpty)
    }

    @Test func probeDoesNotDisplaceASilentPeer() async throws {
        // A peer that does not answer the verification (busy, or AARP lost)
        // keeps its mapping: an unanswered check is not evidence it moved.
        let lan = NodeTestSwitch()
        let server = lan.node(1)
        defer { server.close() }
        let sls = try await server.openSocket(250)
        let serverAddress = try #require(server.address)
        let silent = lan.port(Self.macA1)
        let aAddress = AppleTalkAddress(network: 0xFF00, node: serverAddress.node == 1 ? 2 : 1, socket: 0xFD)
        // A datagram from the silent peer: S gleans its MAC.
        let ddp = DDPHelper.buildLongHeader(destination: sls.address, source: aAddress, protocolType: 3, payload: Data([1]))
        lan.inject(frameFrom: Self.macA1, to: [0x02, 0, 0, 0, 0, 1], ddp: ddp)
        #expect(try await read(sls)?.payload == Data([1]))
        for _ in 0..<10 { lan.inject(probe(aAddress, from: Self.macD)) }
        try await Task.sleep(for: .milliseconds(50))
        _ = try silent.readFrames()
        try await sls.sendDDP(destination: aAddress, sourceSocket: 0, protocolType: 3, payload: Data([2]))
        var received: [DDPDatagram] = []
        let silentDeadline = ContinuousClock.now + .seconds(5)
        while received.isEmpty && ContinuousClock.now < silentDeadline {
            received.append(contentsOf: datagrams(try silent.readFrames()))
            if received.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(received.map(\.payload) == [Data([2])])
    }

    @Test func restartedMacIsFollowedThroughAARP() async throws {
        let lan = NodeTestSwitch()
        let server = lan.node(1)
        defer { server.close() }
        let sls = try await server.openSocket(250)
        let serverAddress = try #require(server.address)
        let node: UInt8 = serverAddress.node == 1 ? 2 : 1
        let aAddress = AppleTalkAddress(network: 0xFF00, node: node, socket: 0xFD)
        let a1 = try await mac(lan, Self.macA1, node: node)
        try await a1.sendDDP(destination: sls.address, sourceSocket: 0xFD, protocolType: 3, payload: Data([1]))
        #expect(try await read(sls)?.payload == Data([1]))
        await a1.close()

        // A restarts with a new MAC on the same node without probing first
        // (worst case), but announces itself (AARP Response). That makes the
        // old mapping suspect; S verifies with an AARP Request and follows
        // the answer. Its data packets alone would not move the mapping.
        let a2 = try await mac(lan, Self.macA2, node: node)
        try await a2.sendDDP(destination: sls.address, sourceSocket: 0xFD, protocolType: 3, payload: Data([2]))
        #expect(try await read(sls)?.payload == Data([2]))
        async let got3 = a2.readDDP(until: .now + .seconds(5))  // a Mac answers AARP while it listens
        try await sls.sendDDP(destination: aAddress, sourceSocket: 0, protocolType: 3, payload: Data([3]))
        #expect(try await got3?.payload == Data([3]))
        // And later, unprompted.
        try await Task.sleep(for: .milliseconds(50))
        async let got4 = a2.readDDP(until: .now + .seconds(5))  // a Mac answers AARP while it listens
        try await sls.sendDDP(destination: aAddress, sourceSocket: 0, protocolType: 3, payload: Data([4]))
        #expect(try await got4?.payload == Data([4]))
    }

    @Test func restartedMacThatProbesIsFollowed() async throws {
        let lan = NodeTestSwitch()
        let server = lan.node(1)
        defer { server.close() }
        let sls = try await server.openSocket(250)
        let serverAddress = try #require(server.address)
        let node: UInt8 = serverAddress.node == 1 ? 2 : 1
        let aAddress = AppleTalkAddress(network: 0xFF00, node: node, socket: 0xFD)
        let a1 = try await mac(lan, Self.macA1, node: node)
        try await a1.sendDDP(destination: sls.address, sourceSocket: 0xFD, protocolType: 3, payload: Data([1]))
        #expect(try await read(sls)?.payload == Data([1]))
        await a1.close()
        // The new incarnation probes its old node (nobody defends it), then
        // takes it; S has not heard from it since.
        for _ in 0..<10 { lan.inject(probe(aAddress, from: Self.macA2)) }
        let a2 = try await mac(lan, Self.macA2, node: node)
        try await Task.sleep(for: .milliseconds(50))
        async let got2 = a2.readDDP(until: .now + .seconds(5))  // a Mac answers AARP while it listens
        try await sls.sendDDP(destination: aAddress, sourceSocket: 0, protocolType: 3, payload: Data([2]))
        #expect(try await got2?.payload == Data([2]))
    }

    /// An NBP LkUp claiming `source`, broadcast (or unicast to `to`) from `mac`.
    private func forgedLookup(from mac: [UInt8], claiming source: AppleTalkAddress, to: [UInt8]? = nil, nodeMac: [UInt8] = [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF], destinationNode: UInt8 = 0xFF) -> Data {
        let lookup = NBPBuilder.lookupPacket(object: "=", type: "AFPServer", zone: "*", id: 0x77, address: source)
        let ddp = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 0, node: destinationNode, socket: 2), source: source,
            protocolType: 2, payload: lookup
        )
        return EtherTalkFramer.buildAppleTalkFrame(destination: MacAddress(bytes: to ?? nodeMac), source: MacAddress(bytes: mac), payload: ddp)
    }

    @Test func forgedFramesDoNotMoveAPeersTraffic() async throws {
        let lan = NodeTestSwitch()
        let server = lan.node(1)
        defer { server.close() }
        let sls = try await server.openSocket(250)
        try sls.registerNBPName(object: "S", type: "AFPServer", zone: "*")
        let serverAddress = try #require(server.address)
        let node: UInt8 = serverAddress.node == 1 ? 2 : 1
        let aAddress = AppleTalkAddress(network: 0xFF00, node: node, socket: 0xFD)
        let a = try await mac(lan, Self.macA1, node: node)
        let d = lan.port(Self.macD)
        try await a.sendDDP(destination: sls.address, sourceSocket: 0xFD, protocolType: 3, payload: Data([1]))
        #expect(try await read(sls)?.payload == Data([1]))

        // Broadcast and unicast frames from D claiming A's address.
        let forgedSource = AppleTalkAddress(network: 0xFF00, node: node, socket: 2)
        lan.inject(frameFrom: Self.macD, frame: forgedLookup(from: Self.macD, claiming: forgedSource))
        lan.inject(frameFrom: Self.macD, frame: forgedLookup(from: Self.macD, claiming: forgedSource, to: [0x02, 0, 0, 0, 0, 1], destinationNode: serverAddress.node))
        let unicast = DDPHelper.buildLongHeader(destination: sls.address, source: aAddress, protocolType: 3, payload: Data([9]))
        lan.inject(frameFrom: Self.macD, to: [0x02, 0, 0, 0, 0, 1], ddp: unicast)
        #expect(try await read(sls)?.payload == Data([9]))

        // Poll up to 5s for the two NBP lookup replies to D's MAC (avoids fixed-sleep CI flakes).
        var atD: [DDPDatagram] = []
        let replyDeadline = ContinuousClock.now + .seconds(5)
        while atD.count < 2 && ContinuousClock.now < replyDeadline {
            atD.append(contentsOf: datagrams(try d.readFrames()))
            if atD.count < 2 {
                try await Task.sleep(for: .milliseconds(15))
            }
        }

        // The lookups were answered at D's MAC (a direct reply to D's frames).
        #expect(atD.allSatisfy { $0.protocolType == 2 })
        #expect(atD.count == 2)
        // Everything else for A still goes to A, and the table still says A.
        // (A also heard D's broadcast lookup: read past it.)
        async let got: AppleTalkDatagram? = {
            let end = ContinuousClock.now + .seconds(5)
            while let next = try await a.readDDP(until: end) {
                if next.protocolType == 3 { return next }
            }
            return nil
        }()
        try await sls.sendDDP(destination: aAddress, sourceSocket: 0, protocolType: 3, payload: Data([3]))
        #expect(try await got?.payload == Data([3]))
        #expect(datagrams(try d.readFrames()).isEmpty, "A's traffic went to D")
        #expect(await server.service.mapping(for: aAddress) == Self.macA1)
    }

    @Test func directReplyReachesARequesterTheTableDoesNotKnow() async throws {
        let lan = NodeTestSwitch()
        let server = lan.node(1)
        defer { server.close() }
        let sls = try await server.openSocket(250)
        try sls.registerNBPName(object: "S", type: "AFPServer", zone: "*")
        let serverAddress = try #require(server.address)
        let requester = AppleTalkAddress(network: 0xFF00, node: serverAddress.node == 1 ? 2 : 1, socket: 0xFD)
        let silent = lan.port(Self.macA1)  // never answers AARP
        let started = ContinuousClock.now
        lan.inject(frameFrom: Self.macA1, frame: forgedLookup(from: Self.macA1, claiming: requester))
        var rawFrames: [Data] = []
        var replies: [DDPDatagram] = []
        while replies.isEmpty, ContinuousClock.now - started < .seconds(5) {
            let chunk = try silent.readFrames()
            rawFrames.append(contentsOf: chunk)
            replies = datagrams(rawFrames)
            if replies.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(replies.count == 1)
        #expect(replies.first?.destination.socket == 0xFD)
        // Deterministically verify zero AARP Request (func 1) packets were emitted for `requester`
        // rather than relying on a flaky wall-clock bound under heavy parallel CI load.
        let requesterProto: [UInt8] = [0, UInt8(requester.network >> 8), UInt8(requester.network & 0xFF), requester.node]
        let aarpRequestsForRequester = rawFrames.filter { frame in
            guard let parsed = EtherTalkFramer.parse(frame), !parsed.isAppleTalk,
                  let msg = AARPHelper.parse(parsed.payload) else { return false }
            return msg.function == 1 && msg.targetProto == requesterProto
        }
        #expect(aarpRequestsForRequester.isEmpty, "the reply triggered AARP instead of replying directly")
        #expect(await server.service.mapping(for: requester) == nil, "a direct reply wrote the table")
    }

    @Test func nodeDefendsItsOwnAddressAgainstAProbe() async throws {
        let lan = NodeTestSwitch()
        let server = lan.node(1)
        defer { server.close() }
        let address = try await server.start()
        let d = lan.port(Self.macD)
        lan.inject(probe(AppleTalkAddress(network: address.network, node: address.node, socket: 0), from: Self.macD))
        let expectedProto: [UInt8] = [0, UInt8(address.network >> 8), UInt8(address.network & 0xFF), address.node]
        var answers: [(UInt16, [UInt8])] = []
        let probeDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < probeDeadline {
            let batch = try d.readFrames().compactMap { frame -> (UInt16, [UInt8])? in
                guard let parsed = EtherTalkFramer.parse(frame), !parsed.isAppleTalk,
                      let message = AARPHelper.parse(parsed.payload) else { return nil }
                return (message.function, message.sourceProto)
            }
            answers.append(contentsOf: batch)
            if answers.contains(where: { $0.0 == 2 && $0.1 == expectedProto }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(answers.contains { $0.0 == 2 && $0.1 == expectedProto })
    }

    @Test func failedDeliveryMakesTheNextSendVerify() async throws {
        let service = LocalAppleTalkService(device: QueuedFrameDevice { _ in }, mac: [0x02, 0, 0, 0, 0, 0x01])
        try await service.setLocalAddress(network: 0xFF00, node: 1)
        let peer = AppleTalkAddress(network: 0xFF00, node: 5, socket: 0)
        await service.learn(1, address: peer, mac: MacAddress(bytes: [0x02, 0, 0, 0, 0, 0x05]))
        #expect(await service.isTrusted(peer))
        await service.deliveryFailed(to: AppleTalkAddress(network: 0xFF00, node: 5, socket: 250))
        #expect(await !service.isTrusted(peer))
        // Still mapped (used if nobody answers), just not trusted.
        #expect(try await service.resolveMACAddress(for: peer, timeoutSeconds: 0) == "02:00:00:00:00:05")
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

    // MARK: - RE Wave 2 Verification: AARP, DDP RX Checksum & Long Header, ATP Control Decoding

    @Test("AARP acquirer defaults match EtherTalk2 atlk:10 (10 x 200 ms) and OTLib$ddp (0xFF00...0xFFFE)")
    func aarpAcquirerAuthenticDefaults() {
        #expect(AppleTalkAddressAcquirer.defaultProbeCount == 10)
        #expect(AppleTalkAddressAcquirer.defaultProbeIntervalSeconds == 0.2)
        #expect(AppleTalkAddressAcquirer.startupNetworkRange == 0xFF00...0xFFFE)
    }

    @Test("Unresolved unicast AARP drops packet with addressUnresolved (-95) instead of broadcasting")
    func unresolvedUnicastAARPDropsInsteadOfBroadcasting() async throws {
        let sentLock = NSLock()
        nonisolated(unsafe) var sentFrames: [Data] = []
        let device = QueuedFrameDevice { frame in
            sentLock.withLock { sentFrames.append(frame) }
        }
        defer { device.close() }

        let service = LocalAppleTalkService(device: device, mac: [0x02, 0xAA, 0x00, 0x00, 0x00, 0x01])
        await service.setAARPRequestTiming(count: 3, interval: .milliseconds(10))
        try await service.setLocalAddress(network: 0xFF00, node: 10)
        // Clear gratuitous announcement
        sentLock.withLock { sentFrames.removeAll() }

        let missingPeer = AppleTalkAddress(network: 0xFF00, node: 99, socket: 250)
        await #expect(throws: AppleTalkIOError.addressUnresolved(AppleTalkAddress(network: 0xFF00, node: 99, socket: 0))) {
            try await service.sendDDP(
                destination: missingPeer,
                sourceSocket: 130,
                protocolType: DDPConstants.protocolATP,
                payload: Data([0x40, 0x01, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00])
            )
        }

        // Verify AARP requests were sent (3 attempts), and ZERO AppleTalk DDP frames were broadcast!
        let frames = sentLock.withLock { sentFrames }
        let ddpFrames = frames.filter { EtherTalkFramer.parse($0)?.isAppleTalk == true }
        let aarpRequests = frames.compactMap { frame -> UInt16? in
            guard let p = EtherTalkFramer.parse(frame), !p.isAppleTalk,
                  let msg = AARPHelper.parse(p.payload) else { return nil }
            return msg.function
        }.filter { $0 == 1 }
        #expect(aarpRequests.count == 3)
        #expect(ddpFrames.isEmpty, "unresolved unicast DDP MUST NOT fall back to broadcastMac 09-00-07-FF-FF-FF")
    }

    @Test("LocalAppleTalkService drops corrupted non-zero DDP checksums and Short DDP frames on EtherTalk (lapType: 2)")
    func localServiceVerifiesDDPChecksumAndEnforcesLongHeader() async throws {
        let localMac: [UInt8] = [0x02, 0xBB, 0x00, 0x00, 0x00, 0x01]
        let peerMac: [UInt8] = [0x02, 0xBB, 0x00, 0x00, 0x00, 0x02]
        let device = QueuedFrameDevice { _ in }
        defer { device.close() }

        let service = LocalAppleTalkService(device: device, mac: localMac, autoRespondToAEP: false)
        try await service.setLocalAddress(network: 0xFF00, node: 10)

        let src = AppleTalkAddress(network: 0xFF00, node: 20, socket: 200)
        let dst = AppleTalkAddress(network: 0xFF00, node: 10, socket: 130)

        // 1. Short DDP header (8 bytes total) wrapped in EtherTalk SNAP — illegal on EtherTalk Phase 2!
        let shortDDP = Data([0x00, 0x08, 130, 200, 0x03, 0xAA, 0xBB, 0xCC])
        device.deliver(EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: localMac),
            source: MacAddress(bytes: peerMac),
            payload: shortDDP
        ))

        // 2. Long DDP with corrupted non-zero checksum (0xDEAD instead of computed ROL16).
        let badCsumDDP = DDPHelper.buildLongHeader(
            destination: dst,
            source: src,
            protocolType: 3,
            payload: Data("corrupt".utf8),
            checksum: 0xDEAD
        )
        device.deliver(EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: localMac),
            source: MacAddress(bytes: peerMac),
            payload: badCsumDDP
        ))

        // 3. Long DDP with valid computed ROL16 checksum.
        let validPayload = Data("authentic".utf8)
        let protoPacket = DDPHelper.buildLongHeader(destination: dst, source: src, protocolType: 3, payload: validPayload)
        let validCsum = DDPHelper.computeChecksum(forLongPacket: protoPacket)
        let goodCsumDDP = DDPHelper.buildLongHeader(
            destination: dst,
            source: src,
            protocolType: 3,
            payload: validPayload,
            checksum: validCsum
        )
        device.deliver(EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: localMac),
            source: MacAddress(bytes: peerMac),
            payload: goodCsumDDP
        ))

        // Only packet #3 should survive!
        let received = try await service.readDDP(until: .now + .milliseconds(200))
        #expect(received?.payload == validPayload)
        let extra = try await service.readDDP(until: .now + .milliseconds(50))
        #expect(extra == nil)
    }

    @Test("DDPHelper.atpControlName and PacketDecoder decode STS and TRel timeout bits 2..0")
    func atpControlSTSAndTRelTimeoutDecoding() {
        #expect(DDPHelper.atpControlName(0x88) == "TResp+STS")
        #expect(DDPHelper.atpControlName(0x98) == "TResp+EOM+STS")
        #expect(DDPHelper.atpControlName(0x60) == "TReq+XO")
        #expect(DDPHelper.atpControlName(0x61) == "TReq+XO+TRel=1m")
        #expect(DDPHelper.atpControlName(0x62) == "TReq+XO+TRel=2m")
        #expect(DDPHelper.atpControlName(0x63) == "TReq+XO+TRel=4m")
        #expect(DDPHelper.atpControlName(0x64) == "TReq+XO+TRel=8m")

        // Verify AppleTalkPacketDecoder includes TRel timeout detail & formatted control byte.
        let dg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 10, sourceSocket: 130,
            destinationNet: 100, destinationNode: 20, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x64, 0x01, 0x12, 0x34, 0x00, 0x00, 0x00, 0x00])
        )
        let decoded = AppleTalkPacketDecoder.decodeDatagram(dg)
        #expect(decoded.summary.contains("TReq+XO+TRel=8m"))
        #expect(decoded.details.contains(where: { $0.field == "ATP TRel Timeout" && $0.value == "8m (4)" }))
    }

    @Test("AppleTalkNode tracks per-peer and interface DDP RX/TX packet counters (ignoring broadcast peer 0xFF)")
    func trafficCountersTrackPerPeerAndInterfaceExcludingBroadcast() async throws {
        let lan = NodeTestSwitch()
        let a = lan.node(1)
        let b = lan.node(2)
        defer { a.close(); b.close() }

        final class HitCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let observerHits = HitCounter()
        a.setTrafficObserver {
            observerHits.inc()
        }

        let sockA = try await a.openSocket(200)
        let sockB = try await b.openSocket(200)
        let addrA = try #require(a.address)
        let addrB = try #require(b.address)

        // 1. Unicast A -> B (2 datagrams)
        let dstB = AppleTalkAddress(network: addrB.network, node: addrB.node, socket: 200)
        try await sockA.sendDDP(destination: dstB, sourceSocket: 200, protocolType: 3, payload: Data([1]))
        try await sockA.sendDDP(destination: dstB, sourceSocket: 200, protocolType: 3, payload: Data([2]))
        _ = try #require(try await read(sockB))
        _ = try #require(try await read(sockB))

        // 2. Unicast B -> A (1 reply datagram)
        let dstA = AppleTalkAddress(network: addrA.network, node: addrA.node, socket: 200)
        try await sockB.sendDDP(destination: dstA, sourceSocket: 200, protocolType: 3, payload: Data([3]))
        _ = try #require(try await read(sockA))

        // 3. Broadcast from A (node == 0xFF): counts in interface TX, NEVER in peerCounts
        let bcast = AppleTalkAddress(network: 0, node: 0xFF, socket: 200)
        try await sockA.sendDDP(destination: bcast, sourceSocket: 200, protocolType: 3, payload: Data([4]))
        _ = try #require(try await read(sockB))

        // 4. Intranode self-delivery on A: does not increment wire TX/RX counters
        let selfBefore = a.trafficSnapshot
        try await sockA.sendDDP(destination: dstA, sourceSocket: 200, protocolType: 3, payload: Data([5]))
        _ = try #require(try await read(sockA))
        let snapA = a.trafficSnapshot
        let snapB = b.trafficSnapshot

        #expect(snapA.txPackets == selfBefore.txPackets)
        #expect(snapA.rxPackets == selfBefore.rxPackets)
        #expect(snapA.txPackets == 3)
        #expect(snapA.rxPackets == 1)
        #expect(snapA.counts(forNetwork: addrB.network, node: addrB.node) == AppleTalkPacketCounts(rxPackets: 1, txPackets: 2))
        #expect(snapA.peerCounts[AppleTalkPeerKey(network: 0, node: 0xFF)] == nil)

        #expect(snapB.rxPackets == 3)
        #expect(snapB.txPackets == 1)
        #expect(snapB.counts(forNetwork: addrA.network, node: addrA.node) == AppleTalkPacketCounts(rxPackets: 3, txPackets: 1))

        let hits = observerHits.count
        #expect(hits >= 4)
    }

    @Test("AppleTalkTrafficSnapshot merges network 0 wildcard fallback and excludes invalid node IDs")
    func trafficSnapshotWildcardFallbackAndInvalidNodeFiltering() {
        let tracker = AppleTalkTrafficTracker()
        tracker.recordRx(sourceNetwork: 0, sourceNode: 42, count: 2)
        tracker.recordRx(sourceNetwork: 65280, sourceNode: 42, count: 3)
        tracker.recordTx(destinationNetwork: 65280, destinationNode: 42, count: 4)
        // Broadcast (0xFF) and unknown (0x00) count in interface totals only
        tracker.recordTx(destinationNetwork: 0, destinationNode: 0xFF, count: 5)
        tracker.recordRx(sourceNetwork: 0, sourceNode: 0x00, count: 1)

        let snap = tracker.snapshot()
        #expect(snap.rxPackets == 6)
        #expect(snap.txPackets == 9)
        #expect(snap.totalPackets == 15)
        #expect(snap.counts(forNetwork: 65280, node: 42) == AppleTalkPacketCounts(rxPackets: 5, txPackets: 4))
        #expect(snap.peerCounts[AppleTalkPeerKey(network: 0, node: 0xFF)] == nil)
        #expect(snap.peerCounts[AppleTalkPeerKey(network: 0, node: 0x00)] == nil)
    }

    @Test("AppleTalkTrafficTracker records third-party peer flows with bounded FIFO eviction, broadcast exclusion, and strict Hub separation")
    func trafficTrackerPeerFlowCountingEvictionAndSeparation() {
        let tracker = AppleTalkTrafficTracker()

        // 1. Valid unicast peer-to-peer flows (Mac A <-> Mac B)
        tracker.recordPeerFlow(sourceNetwork: 100, sourceNode: 55, destinationNetwork: 100, destinationNode: 42, count: 3)
        tracker.recordPeerFlow(sourceNetwork: 100, sourceNode: 55, destinationNetwork: 100, destinationNode: 42, count: 2)
        tracker.recordPeerFlow(sourceNetwork: 100, sourceNode: 42, destinationNetwork: 100, destinationNode: 55, count: 1)

        // 2. Excluded cases: broadcast (0xFF), unknown (0x00), self-loop (source == destination), zero count
        tracker.recordPeerFlow(sourceNetwork: 100, sourceNode: 55, destinationNetwork: 100, destinationNode: 0xFF)
        tracker.recordPeerFlow(sourceNetwork: 100, sourceNode: 0xFF, destinationNetwork: 100, destinationNode: 42)
        tracker.recordPeerFlow(sourceNetwork: 100, sourceNode: 0x00, destinationNetwork: 100, destinationNode: 42)
        tracker.recordPeerFlow(sourceNetwork: 100, sourceNode: 55, destinationNetwork: 100, destinationNode: 0x00)
        tracker.recordPeerFlow(sourceNetwork: 100, sourceNode: 55, destinationNetwork: 100, destinationNode: 55)
        tracker.recordPeerFlow(sourceNetwork: 100, sourceNode: 55, destinationNetwork: 100, destinationNode: 42, count: 0)

        let snap = tracker.snapshot()
        // Crucial separation: third-party flows MUST NOT increment Hub interface or per-peer counts!
        #expect(snap.rxPackets == 0)
        #expect(snap.txPackets == 0)
        #expect(snap.totalPackets == 0)
        #expect(snap.peerCounts.isEmpty)

        let flowAB = AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: 100, node: 55),
            destination: AppleTalkPeerKey(network: 100, node: 42)
        )
        let flowBA = AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: 100, node: 42),
            destination: AppleTalkPeerKey(network: 100, node: 55)
        )
        #expect(snap.peerFlows.count == 2)
        #expect(snap.peerFlows[flowAB] == 5)
        #expect(snap.peerFlows[flowBA] == 1)
        #expect(snap.totalPeerFlowPackets == 6)

        // 3. Bounded FIFO eviction at maxTrackedFlows (256)
        tracker.reset()
        let limit = AppleTalkTrafficTracker.maxTrackedFlows
        for idx in 0..<limit {
            let net = UInt16(1000 + idx)
            tracker.recordPeerFlow(sourceNetwork: net, sourceNode: 10, destinationNetwork: net, destinationNode: 20)
        }
        #expect(tracker.snapshot().peerFlows.count == limit)

        // Steady-state update to an existing flow must NOT evict anything
        tracker.recordPeerFlow(sourceNetwork: 1000, sourceNode: 10, destinationNetwork: 1000, destinationNode: 20, count: 4)
        let firstKey = AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: 1000, node: 10),
            destination: AppleTalkPeerKey(network: 1000, node: 20)
        )
        #expect(tracker.snapshot().peerFlows[firstKey] == 5)

        // Inserting flow #257 evicts oldest inserted flow (net 1000) and keeps table bounded at 256
        let overflowNet = UInt16(1000 + limit)
        tracker.recordPeerFlow(sourceNetwork: overflowNet, sourceNode: 10, destinationNetwork: overflowNet, destinationNode: 20)
        let evictedSnap = tracker.snapshot()
        #expect(evictedSnap.peerFlows.count == limit)
        #expect(evictedSnap.peerFlows[firstKey] == nil)
        let newestKey = AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: overflowNet, node: 10),
            destination: AppleTalkPeerKey(network: overflowNet, node: 20)
        )
        #expect(evictedSnap.peerFlows[newestKey] == 1)
    }

    @Test("AppleTalkNode.extractThirdPartyDDPFlow extracts unicast peer frames and ignores broadcasts, AARP, and local node")
    func extractThirdPartyDDPFlowFiltersCorrectly() {
        let localMAC: [UInt8] = [0x02, 0xAF, 0x7A, 0x00, 0x00, 0x01]
        let sys6MAC: [UInt8] = [0xB2, 0x00, 0x00, 0x00, 0x06, 0x08]
        let sys7MAC: [UInt8] = [0xB2, 0x00, 0x00, 0x00, 0x07, 0x55]
        let localAddr = AppleTalkAddress(network: 0xFF01, node: 10, socket: 0)
        let sys6Addr = AppleTalkAddress(network: 0xFF02, node: 20, socket: 130)
        let sys7Addr = AppleTalkAddress(network: 0xFF03, node: 30, socket: 250)

        // 1. Valid third-party unicast EtherTalk Phase 2 DDP (Sys6 -> Sys7)
        let ddp = DDPHelper.buildLongHeader(destination: sys7Addr, source: sys6Addr, protocolType: 3, payload: Data([0x40, 0x01]))
        let peerFrame = EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: sys7MAC),
            source: MacAddress(bytes: sys6MAC),
            payload: ddp
        )
        let extracted = AppleTalkNode.extractThirdPartyDDPFlow(
            fromEthernetFrame: peerFrame,
            localMAC: localMAC,
            localAddress: localAddr
        )
        #expect(extracted == AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: 0xFF02, node: 20),
            destination: AppleTalkPeerKey(network: 0xFF03, node: 30)
        ))

        // 2. Frame addressed to localMAC -> nil (must be handled by AfterTalk's own node)
        let toLocalFrame = EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: localMAC),
            source: MacAddress(bytes: sys6MAC),
            payload: DDPHelper.buildLongHeader(destination: localAddr, source: sys6Addr, protocolType: 3, payload: Data([1]))
        )
        #expect(AppleTalkNode.extractThirdPartyDDPFlow(fromEthernetFrame: toLocalFrame, localMAC: localMAC, localAddress: localAddr) == nil)

        // 3. EtherTalk multicast (09:00:07:FF:FF:FF) -> nil
        let mcastFrame = EtherTalkFramer.buildAppleTalkFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: MacAddress(bytes: sys6MAC),
            payload: ddp
        )
        #expect(AppleTalkNode.extractThirdPartyDDPFlow(fromEthernetFrame: mcastFrame, localMAC: localMAC, localAddress: localAddr) == nil)

        // 4. AARP frame (0x80F3) -> nil
        let aarpPayload = AARPHelper.buildProbe(
            sourceMac: MacAddress(bytes: sys6MAC),
            sourceProto: AARPHelper.phase2ProtocolAddress(network: 0xFF02, node: 20)
        )
        let aarpFrame = EtherTalkFramer.buildAARPFrame(
            destination: MacAddress(bytes: sys7MAC),
            source: MacAddress(bytes: sys6MAC),
            payload: aarpPayload
        )
        #expect(AppleTalkNode.extractThirdPartyDDPFlow(fromEthernetFrame: aarpFrame, localMAC: localMAC, localAddress: localAddr) == nil)

        // 5. Unicast L2 frame whose DDP destination matches localAddress -> nil
        let spoofedDstLocal = EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: sys7MAC),
            source: MacAddress(bytes: sys6MAC),
            payload: DDPHelper.buildLongHeader(destination: localAddr, source: sys6Addr, protocolType: 3, payload: Data([1]))
        )
        #expect(AppleTalkNode.extractThirdPartyDDPFlow(fromEthernetFrame: spoofedDstLocal, localMAC: localMAC, localAddress: localAddr) == nil)
    }
}
