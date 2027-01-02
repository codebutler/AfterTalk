// CoreRecoveryTests.swift
// AppleTalkCoreTests
//
// How the AppleTalk core copes with idle devices, several routers, lost packets, restarted Macs and
// network interfaces that go away.

import Foundation
import Testing
import TestSupport
@testable import AppleTalkCore

private final class PollOnlyDevice: RawFrameDevice, @unchecked Sendable {
    let lock = NSLock(); var reads = 0
    func readFrames() throws -> [Data] { lock.withLock { reads += 1 }; return [] }
    func writeFrame(_ frame: Data) throws {}
    func close() {}
    var count: Int { lock.withLock { reads } }
}
private final class Box: @unchecked Sendable {
    let lock = NSLock(); private var v = 0
    func set(_ x: Int) { lock.withLock { v = x } }
    var value: Int { lock.withLock { v } }
}
/// Delivers a frame, and lets another sender on the service drain it, just before the reader parks.
private final class GapDevice: RawFrameDevice, @unchecked Sendable {
    let q = QueuedFrameDevice { _ in }
    let used = Box()
    var hook: (@Sendable () async -> Void)?
    func readFrames() throws -> [Data] { try q.readFrames() }
    func writeFrame(_ f: Data) throws {}
    func close() { q.close() }
    func waitForFrames(until d: ContinuousClock.Instant?) async throws -> Bool {
        if d == nil, used.value == 0 { used.set(1); await hook?() }
        return try await q.waitForFrames(until: d)
    }
}
/// A network interface: `fail()` makes it go away.
private final class PipeInterface: RawEthernetIO, @unchecked Sendable {
    private let pipe = Pipe()
    private let state = Box()
    let closed = Box()
    var hardwareAddressBytes: [UInt8]? { [2, 0, 0, 0, 0, 1] }
    var fileDescriptor: Int32 { pipe.fileHandleForReading.fileDescriptor }
    func fail() throws {
        state.set(1)
        try pipe.fileHandleForWriting.write(contentsOf: Data([1]))
    }
    func readFrames() throws -> [Data] {
        if state.value == 1 { throw AppleTalkIOError.hardwareAddressUnavailable }
        return []
    }
    func writeFrame(_ frame: Data) throws {}
    func close() { closed.set(1) }
}

@Suite("Core recovery", .timeLimit(.minutes(2)))
struct CoreRecoveryTests {
    @Test("A node on a device that cannot wait does not spin")
    func idleNode() async throws {
        let device = PollOnlyDevice()
        var limits = AppleTalkNode.Limits()
        limits.aarpProbeIntervalSeconds = 0.005
        let node = AppleTalkNode(device: device, mac: [2, 0, 0, 0, 0, 1], limits: limits)
        _ = try await node.start()
        let before = device.count
        try await Task.sleep(for: .milliseconds(500))
        #expect(device.count - before < 400)
        node.close()
    }

    @Test("Datagrams from a remote station stay trusted when another router is heard")
    func twoRouters() async throws {
        let lan = VirtualEthernet()
        let macA: [UInt8] = [2,0,0,0,0,0xA], macB: [UInt8] = [2,0,0,0,0,0xB]
        for (mac, n) in [(macA, UInt8(1)), (macB, UInt8(2))] {
            lan.add(mac: mac) { f in
                guard let p = EtherTalkFramer.parse(f), !p.isAppleTalk, let m = AARPHelper.parse(p.payload),
                      m.function == 1, m.targetProto == [0, 0, 10, n] else { return }
                let r = AARPHelper.buildResponse(sourceMac: MacAddress(bytes: mac), sourceProto: [0,0,10,n], targetMac: m.sourceMac, targetProto: m.sourceProto)
                lan.forward(EtherTalkFramer.buildAARPFrame(destination: m.sourceMac, source: MacAddress(bytes: mac), payload: r), from: mac)
            }
        }
        let node = lan.node(1)
        let me = try await node.start(networkRange: 10...10)
        if me.node < 3 { return }
        func rtmp(_ mac: [UInt8], _ n: UInt8) {
            let p = RTMPBuilder.extendedResponsePacket(routerNet: 10, routerNode: n, rangeStart: 10, rangeEnd: 10)
            let d = DDPHelper.buildLongHeader(destination: .init(network: 0, node: 255, socket: 1), source: .init(network: 10, node: n, socket: 1), protocolType: 1, payload: p)
            lan.forward(EtherTalkFramer.buildAppleTalkFrame(destination: EtherTalkConstants.broadcastMac, source: MacAddress(bytes: mac), payload: d), from: mac)
        }
        let sock = try await node.openSocket(200)
        rtmp(macA, 1); try await Task.sleep(for: .milliseconds(50))
        // A remote station's datagram, forwarded by router A.
        let d = DDPHelper.buildLongHeader(destination: .init(network: 10, node: me.node, socket: 200), source: .init(network: 20, node: 5, socket: 250), protocolType: 3, payload: Data([0x64,1,0,1,0,0,0,0]))
        lan.forward(EtherTalkFramer.buildAppleTalkFrame(destination: MacAddress(bytes: [2,0,0,0,0,1]), source: MacAddress(bytes: macA), payload: d), from: macA)
        let got = try #require(try await sock.readDDP()); let link = try #require(got.linkSource)
        let remote = AppleTalkAddress(network: 20, node: 5, socket: 0)
        #expect(await sock.verifyBinding(remote, expected: link))
        #expect(await sock.pinBinding(remote, mac: link))
        rtmp(macB, 2); try await Task.sleep(for: .milliseconds(50))
        #expect(await sock.isTrustedBinding(remote, expected: link))
        #expect(await sock.verifyBinding(remote, expected: link))
        await sock.unpinBinding(remote)
        node.close()
    }
    @Test("Names are measured in the bytes that go on the wire")
    func accentedNames() async throws {
        let lan = VirtualEthernet()
        let node = lan.node(1)
        defer { node.close() }
        let socket = try await node.openSocket()
        let name = "Bibliothèque générale à l'étage" // 31 bytes in MacRoman, 36 in UTF-8
        #expect(NBPNameMatcher.fitted(name) == name)
        try socket.registerNBPName(object: name, type: "AFPServer", zone: "*")
        _ = try await node.lookup(type: "AFPServer", zone: name, timeout: .milliseconds(50))
    }

    @Test("An ADSP transfer goes on at full speed after an outage")
    func adspOutage() async throws {
        let lan = VirtualEthernet()
        let a = lan.node(1), b = lan.node(2)
        defer { a.close(); b.close() }
        _ = try await a.start()
        _ = try await b.start()
        let listener = try await ADSPListener.listen(on: a, socket: 200)
        async let accepted = listener.accept()
        let client = try await ADSPConnection.connect(to: #require(listener.localAddress), using: b)
        let server = try await accepted
        let received = Box()
        let total = 600_000
        let receiver = Task {
            while received.value < total, let chunk = try await server.receive() { received.set(received.value + chunk.data.count) }
        }
        let sender = Task { try await client.send(Data(repeating: 7, count: total)) }
        while received.value < 200_000 { try await Task.sleep(for: .milliseconds(1)) }
        lan.setDropPredicate { _ in true }
        try await Task.sleep(for: .seconds(1))
        lan.setDropPredicate(nil)

        // One packet per retransmission timeout would take minutes.
        let deadline = ContinuousClock.now + .seconds(30)
        while received.value < total, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(received.value == total)
        receiver.cancel()
        sender.cancel()
        await client.close(abort: true)
        await listener.close()
    }

    @Test("A restarted Mac can open an ADSP connection from the same socket again")
    func adspReconnect() async throws {
        let lan = VirtualEthernet(); let a = lan.node(1), b = lan.node(2)
        defer { a.close(); b.close() }
        _ = try await a.start(); _ = try await b.start()
        let lis = try await ADSPListener.listen(on: a, socket: 200)
        let dst = try #require(lis.localAddress)
        let s = try await b.openSocket(250)
        func open(_ code: ADSPControlCode, _ id: UInt16, _ dstID: UInt16) async throws {
            let p = ADSPPacket.open(code: code, sourceConnID: id, firstByteSeq: 0, nextRecvSeq: 0, recvWindow: 4096, parameters: .init(destinationConnID: dstID))
            try await s.sendDDP(destination: dst, sourceSocket: 250, protocolType: 7, payload: ADSPWire.encode(p))
        }
        func next() async throws -> ADSPPacket { try ADSPWire.decode(#require(try await s.readDDP()).payload) }
        try await open(.openRequest, 11, 0)
        let r = try await next(); try await open(.openAck, 11, r.header.sourceConnID)
        _ = try await lis.accept()
        // The Mac restarts and opens again from the same socket.
        try await open(.openRequest, 77, 0)
        // The first connection is probed. Its Mac knows nothing of it any more and keeps silent, so
        // the new request is accepted.
        var answer = try await next()
        // (Everything the old connection sends, its close included, has the old connection's ID.)
        while answer.header.sourceConnID == r.header.sourceConnID { answer = try await next() }
        #expect(answer.header.descriptor.controlCode == .openRequestAndAck, "\(answer)")
        await lis.close()
    }

    @Test("An interface that goes away is opened again")
    func interfaceReturns() async throws {
        let devices = [PipeInterface(), PipeInterface()]
        let attempts = Box()
        let adapter = AppleTalkIOAdapter(reopenInterval: .milliseconds(20)) { _, _ in
            attempts.set(attempts.value + 1)
            switch attempts.value {
            case 1: return devices[0]
            case 2: throw AppleTalkIOError.hardwareAddressUnavailable // Still gone.
            default: return devices[1]
            }
        }
        try await adapter.open(interface: "test0", promiscuous: false)
        try devices[0].fail()
        let deadline = ContinuousClock.now + .seconds(10)
        while attempts.value < 3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(attempts.value == 3)
        #expect(devices[0].closed.value == 1)
        try await Task.sleep(for: .milliseconds(100))
        #expect(devices[1].closed.value == 0)
        await adapter.close()
        // The device closes once Dispatch stopped watching its descriptor.
        while devices[1].closed.value == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(devices[1].closed.value == 1)
    }

    @Test("A reader wakes up for a datagram that another sender took from the device")
    func datagramTakenByAnotherSender() async throws {
        let device = GapDevice()
        let service = LocalAppleTalkService(device: device, mac: [2, 0, 0, 0, 0, 1])
        try await service.setLocalAddress(network: 0xFF00, node: 5)
        await service.setAARPRequestTiming(count: 1, interval: .milliseconds(50))
        let datagram = DDPHelper.buildLongHeader(
            destination: .init(network: 0xFF00, node: 5, socket: 200), source: .init(network: 0xFF00, node: 9, socket: 200),
            protocolType: 3, payload: Data([1])
        )
        let frame = EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: [2, 0, 0, 0, 0, 1]), source: MacAddress(bytes: [2, 0, 0, 0, 0, 9]), payload: datagram
        )
        device.hook = {
            device.q.deliver(frame)
            _ = await service.linkTarget(for: .init(network: 0xFF00, node: 33, socket: 0))
        }
        let done = Box()
        let reader = Task { if try await service.readDDP() != nil { done.set(1) } }
        let deadline = ContinuousClock.now + .seconds(10)
        while done.value == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done.value == 1)
        reader.cancel()
        device.close()
    }
}

/// Opens a serial port slowly the first time.
private actor SlowSerialFactory {
    private let bus = VirtualTashTalkBus()
    private(set) var calls = 0
    private var gate: CheckedContinuation<Void, Never>?

    func make() async -> any SerialByteStream {
        calls += 1
        let name = "port\(calls)"
        if calls == 1 { await withCheckedContinuation { gate = $0 } }
        return bus.attachPort(name: name)
    }
    var isWaiting: Bool { gate != nil }
    func openGate() {
        gate?.resume()
        gate = nil
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var isDone = false
    func isFirst() -> Bool { lock.withLock { defer { isDone = true }; return !isDone } }
}

@Suite("Opening again and closing", .timeLimit(.minutes(3)))
struct ReopenAndCloseTests {
    @Test("A TashTalk port that is closed while it opens can be opened again at once")
    func reopenWhileOpening() async throws {
        let factory = SlowSerialFactory()
        let service = TashTalkService(
            probeCount: 2, probeInterval: .milliseconds(5), streamFactory: { await factory.make() }
        )
        let first = Task { try await service.open(interface: "tashtalk:///virtual", promiscuous: false) }
        #expect(await eventually(within: .seconds(60)) { await factory.isWaiting })
        await service.close()
        let second = Task { try await service.open(interface: "tashtalk:///virtual", promiscuous: false) }
        try await Task.sleep(for: .milliseconds(100))
        await factory.openGate()
        try await second.value
        await #expect(throws: (any Error).self) { try await first.value }
        #expect(await service.acquiredLocalAddress() != nil)
        await service.close()
    }

    @Test("Closing an ADSP connection waits for data that has to be sent again")
    func closeAfterLoss() async throws {
        let lan = VirtualEthernet()
        let a = lan.node(1), b = lan.node(2)
        defer { a.close(); b.close() }
        let base = try await a.start()
        _ = try await b.start()
        let listener = try await ADSPListener.listen(on: a, socket: 220)
        async let accepted = listener.accept()
        let client = try await ADSPConnection.connect(
            to: AppleTalkAddress(network: base.network, node: base.node, socket: 220), using: b
        )
        let server = try await accepted
        let lost = Once()
        lan.setDropPredicate { frame in
            guard let packet = AppleTalkPacketDecoder.decodeFrame(frame), packet.protocolKind == .adsp,
                  packet.summary.contains("ADSP Data") else { return false }
            return lost.isFirst()
        }
        let reader = Task {
            var count = 0
            while let chunk = try await server.receive() { count += chunk.data.count }
            return count
        }
        try await client.send(Data(repeating: 7, count: 4000), eom: true)
        await client.close()
        #expect(try await reader.value == 4000)
    }

    @Test("Zones are asked for by their exact names, with spaces at the ends")
    func zonesWithSpaces() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 100, node: 5, socket: 0), localTalk: false)
        try await link.open(interface: "x", promiscuous: false)
        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), defaultZone: "Lab"
        )
        func zoneAskedFor(zones: [String], target: String?) async throws -> [Bool] {
            let before = await link.sent.count
            _ = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
                io: link, localAddress: AppleTalkAddress(network: 100, node: 5, socket: 0), replySocket: 0x26,
                router: router, zones: zones, targetZone: target, timeout: .milliseconds(200),
                retryInterval: .milliseconds(100)
            )
            // A Pascal string: 11 characters, the first one a space.
            return await link.sent.dropFirst(before).map { $0.payload.range(of: Data([11]) + Data(" First Zone".utf8)) != nil }
        }
        let listed = try await zoneAskedFor(zones: [" First Zone"], target: nil)
        #expect(!listed.isEmpty && listed.allSatisfy { $0 })
        let chosen = try await zoneAskedFor(zones: [], target: " First Zone")
        #expect(!chosen.isEmpty && chosen.allSatisfy { $0 })
    }
}
