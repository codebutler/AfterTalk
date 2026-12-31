// CoreRobustnessTests.swift
// AppleTalkCoreTests
//
// Regression tests for hostile input, slow peers and races in the shared transports.

#if !os(WASI)

import Foundation
import Testing
@testable import AppleTalkCore

@Suite("AppleTalkCore robustness", .timeLimit(.minutes(1)))
struct CoreRobustnessTests {
    // MARK: - SLP

    @Test("Deeply nested SLP predicates are refused instead of overflowing the stack")
    func slpNestingLimit() {
        let limit = SLPPredicateParser.maxNesting
        func nested(_ depth: Int) -> String {
            // The innermost item is itself in parentheses.
            String(repeating: "(!", count: depth - 1) + "(a=1)" + String(repeating: ")", count: depth - 1)
        }
        #expect(SLPPredicateParser.parse(nested(limit)) != nil)
        #expect(SLPPredicateParser.parse(nested(limit + 1)) == nil)
        #expect(SLPPredicateParser.parse(String(repeating: "(!", count: 20_000)) == nil)
        #expect(!SLPMatcher.predicateMatches(nested(20_000), attributes: []))
        // Siblings are not nesting.
        let wide = "(|" + String(repeating: "(a=1)", count: 200) + ")"
        #expect(SLPPredicateParser.parse(wide) != nil)
    }

    // MARK: - RawFrameSource

    private final class PipeDevice: RawEthernetIO, @unchecked Sendable {
        private let ends: (read: Int32, write: Int32)
        init() {
            var descriptors: [Int32] = [-1, -1]
            _ = pipe(&descriptors)
            ends = (descriptors[0], descriptors[1])
        }
        var fileDescriptor: Int32 { ends.read }
        func readFrames() throws -> [Data] { [] }
        func writeFrame(_ frame: Data) throws {}
        func waitForFrames(until deadline: ContinuousClock.Instant?) async throws -> Bool { false }
        func close() {
            _ = Foundation.close(ends.read)
            _ = Foundation.close(ends.write)
        }
    }

    @Test("Demand that arrives before the reader is paused keeps it running")
    func rawFrameSourceLostWakeup() {
        let source = RawFrameSource(device: PipeDevice())
        source.start()
        defer { source.stop() }

        var mark = source.demandMark()
        source.suspendReading(unlessDemandSince: mark)
        #expect(source.isReadingSuspended)
        source.resumeReadingIfSuspended()
        #expect(!source.isReadingSuspended)

        mark = source.demandMark()
        source.resumeReadingIfSuspended()
        source.suspendReading(unlessDemandSince: mark)
        #expect(!source.isReadingSuspended)
    }

    // MARK: - UDP Ethernet

    private func aarpFrame(_ last: UInt8) -> Data {
        let mac = MacAddress(bytes: [0x02, 0, 0, 0, 0, last])
        return EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: mac,
            payload: AARPHelper.buildProbe(sourceMac: mac, sourceProto: [0, 0xFF, 0x00, last])
        )
    }

    /// Two devices that name each other as remote.
    private func devicePair() throws -> (UDPEthernetDevice, UDPEthernetDevice) {
        let probe = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:9")
        let port = probe.boundLocalPort
        probe.close()
        let a = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:0@127.0.0.1:\(port)")
        let b = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:\(port)@127.0.0.1:\(a.boundLocalPort)")
        return (a, b)
    }

    @Test("Frames from anyone but the configured remote are discarded")
    func udpEthernetSenderCheck() async throws {
        let (device, remote) = try devicePair()
        let stranger = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:\(device.boundLocalPort)")
        defer { device.close(); remote.close(); stranger.close() }

        try stranger.writeFrame(aarpFrame(1))
        try remote.writeFrame(aarpFrame(2))
        var frames: [Data] = []
        let deadline = ContinuousClock.now + .seconds(5)
        while frames.isEmpty, ContinuousClock.now < deadline {
            _ = try await device.waitForFrames(until: deadline)
            frames += try device.readFrames()
        }
        #expect(frames == [aarpFrame(2)])
    }

    @Test("The I/O adapter hands out every raw frame and waits for one until the deadline")
    func adapterReadFrame() async throws {
        let probe = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:9")
        let port = probe.boundLocalPort
        probe.close()
        // The remote's port is only known once it is bound, so the adapter takes the fixed one.
        let remote = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:0@127.0.0.1:\(port)")
        let adapter = AppleTalkIOAdapter()
        try await adapter.open(interface: "udp://127.0.0.1:\(port)@127.0.0.1:\(remote.boundLocalPort)", promiscuous: false)
        defer { remote.close() }

        for last in UInt8(1)...5 { try remote.writeFrame(aarpFrame(last)) }
        var frames: [Data] = []
        while frames.count < 5 {
            frames.append(try #require(try await adapter.readFrame(until: .now + .seconds(5))))
        }
        #expect(frames == (UInt8(1)...5).map(aarpFrame))

        let start = ContinuousClock.now
        #expect(try await adapter.readFrame(until: start + .milliseconds(100)) == nil)
        #expect(ContinuousClock.now - start >= .milliseconds(90))
        await adapter.close()
    }

    // MARK: - Address acquisition

    private actor SilentFrameIO: AppleTalkDatagramIO, AppleTalkFrameIO, AppleTalkHardwareAddressProviding {
        private(set) var reads = 0
        func hardwareAddress() async throws -> [UInt8] { [0x02, 0, 0, 0, 0, 1] }
        func open(interface: String, promiscuous: Bool) async throws {}
        func close() async {}
        func setLocalAddress(network: UInt16, node: UInt8) async throws {}
        func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {}
        func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
        func readDDP() async throws -> AppleTalkDatagram? { nil }
        func sendFrame(_ frame: Data) async throws {}
        func readFrame() async throws -> Data? {
            reads += 1
            return nil
        }
    }

    @Test("Waiting for AARP conflicts does not spin")
    func acquirerDoesNotSpin() async throws {
        let io = SilentFrameIO()
        _ = try await AppleTalkAddressAcquirer.acquire(interface: "test", io: io, probeCount: 2, probeIntervalSeconds: 0.1)
        #expect(await io.reads <= 120)
    }

    // MARK: - Two readers

    @Test("A second reader does not leave the first one waiting forever")
    func displacedReaders() async throws {
        let ltoudp = LToUDPService(preferredNode: 12, probeCount: 1, probeInterval: .milliseconds(1), bus: LToUDPPacketBus())
        try await ltoudp.open(interface: "ltoudp://test", promiscuous: true)
        try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
            for _ in 0..<4 { group.addTask { try await ltoudp.readDDP() } }
            for try await datagram in group { #expect(datagram == nil) }
        }
        await ltoudp.close()

        let tash = TashTalkService(
            preferredNode: 15, probeCount: 1, probeInterval: .milliseconds(1),
            serialStream: VirtualTashTalkBus().attachPort(name: "a")
        )
        try await tash.open(interface: "tashtalk://test", promiscuous: true)
        try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
            for _ in 0..<4 { group.addTask { try await tash.readDDP() } }
            for try await datagram in group { #expect(datagram == nil) }
        }
        await tash.close()

        let queue = DatagramQueue(capacity: 8)
        async let first = queue.pop()
        async let second = queue.pop()
        for socket in UInt8(1)...2 {
            queue.push(AppleTalkDatagram(
                sourceNet: 1, sourceNode: 1, sourceSocket: socket,
                destinationNet: 1, destinationNode: 2, destinationSocket: 9,
                protocolType: 3, payload: Data()
            ))
        }
        #expect(Set([try await first.sourceSocket, try await second.sourceSocket]) == [1, 2])
    }

    // MARK: - ADSP

    /// Sends to node 9 never finish, like ones waiting for an unreachable station.
    private actor StallingIO: AppleTalkDatagramIO {
        private(set) var openAcksToNode2 = 0
        private let inbox = DatagramQueue(capacity: 64)

        func open(interface: String, promiscuous: Bool) async throws {}
        func setLocalAddress(network: UInt16, node: UInt8) async throws {}
        func close() async { inbox.close() }
        func readDDP() async throws -> AppleTalkDatagram? { try await inbox.pop() }
        func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
            if destination.node == 9 {
                try await Task.sleep(for: .seconds(30))
            } else if destination.node == 2, let packet = try? ADSPWire.decode(payload),
                      packet.header.descriptor.controlCode == .openRequestAndAck {
                openAcksToNode2 += 1
            }
        }
        func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}

        func requestOpen(from node: UInt8, version: UInt16 = ADSPConstants.protocolVersion) throws {
            let request = try ADSPWire.encode(ADSPPacket.open(
                code: .openRequest, sourceConnID: 700 + UInt16(node), firstByteSeq: 0, nextRecvSeq: 0, recvWindow: 4096,
                parameters: ADSPOpenParameters(version: version, destinationConnID: 0, attnRecvSeq: 0)
            ))
            inbox.push(AppleTalkDatagram(
                sourceNet: 100, sourceNode: node, sourceSocket: 150,
                destinationNet: 100, destinationNode: 1, destinationSocket: 200,
                protocolType: ADSPConstants.ddpType, payload: request
            ))
        }
    }

    @Test("An unreachable ADSP peer does not hold up connections from others")
    func adspListenerDoesNotStall() async throws {
        let io = StallingIO()
        let listener = await ADSPListener.listen(on: io, localSocket: 200)
        try await io.requestOpen(from: 9)
        try await io.requestOpen(from: 9, version: 0x0200) // Denied, and the denial cannot be sent.
        try await io.requestOpen(from: 2)
        let deadline = ContinuousClock.now + .seconds(5)
        while await io.openAcksToNode2 == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await io.openAcksToNode2 > 0)
        await listener.close()
        await io.close()
    }
}

#endif
