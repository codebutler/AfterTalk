// NATAndGatewayRobustnessTests.swift
// MacIPGatewayTests
//
// TCP flow control, isolation between flows, host access limits and gateway robustness, with
// hand-made packets against servers on loopback.

#if !os(WASI)

import Foundation
import NIOCore
import NIOPosix
import Synchronization
import TestSupport
import Testing
@testable import AppleTalkCore
@testable import MacIPGateway

@Suite("NAT and gateway robustness", .timeLimit(.minutes(1)))
struct NATAndGatewayRobustnessTests {
    private static let gateway = IPv4Address(192, 168, 199, 1)
    private static let client = IPv4Address(192, 168, 199, 10)

    /// Packets the engine sent to the Mac.
    private actor Outbox {
        private var packets: [IPv4Packet] = []
        func append(_ data: Data) {
            if let packet = IPv4Packet.parse(data, validateChecksum: true) { packets.append(packet) }
        }
        func pop() -> IPv4Packet? { packets.isEmpty ? nil : packets.removeFirst() }

        nonisolated func next(within timeout: Duration = .seconds(5)) async throws -> IPv4Packet? {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if let packet = await pop() { return packet }
                try await Task.sleep(for: .milliseconds(2))
            }
            return nil
        }
    }

    private struct Harness {
        let nat: UserspaceNATEngine
        let outbox = Outbox()

        init(ports: [UInt16], mss: UInt16 = 536) async {
            let outbox = self.outbox
            nat = UserspaceNATEngine(
                gatewayIP: gateway,
                dnsServer: IPv4Address(1, 1, 1, 1),
                maxTCPMSS: mss,
                enableICMPProxy: false,
                hostServices: .standard(adding: ports),
                emitIPv4: { await outbox.append($0) }
            )
            await nat.start()
        }

        func sendTCP(
            to port: UInt16, at remote: IPv4Address = gateway, from clientPort: UInt16 = 2000,
            _ flags: TCPFlags, seq: UInt32, ack: UInt32 = 0, window: UInt16 = 8192, payload: Data = Data()
        ) async {
            let segment = TCPPacket(
                sourcePort: clientPort, destinationPort: port, sequenceNumber: seq, acknowledgmentNumber: ack,
                flags: flags, windowSize: window, options: Data(), payload: payload
            )
            await nat.handleInboundPacket(IPv4Packet(
                identification: 1, ttl: 64, protocolNumber: IPProtocol.tcp.rawValue, source: client, destination: remote,
                payload: segment.serialize(sourceIP: client, destinationIP: remote)
            ))
        }

        func sendUDP(to port: UInt16, at remote: IPv4Address = gateway, _ payload: String) async {
            await nat.handleInboundPacket(IPv4Packet(
                identification: 1, ttl: 64, protocolNumber: IPProtocol.udp.rawValue, source: client, destination: remote,
                payload: UDPPacket(sourcePort: 3000, destinationPort: port, payload: Data(payload.utf8))
                    .serialize(sourceIP: client, destinationIP: remote)
            ))
        }

        // Long, because a busy CI machine can stop the whole process for many seconds.
        func nextTCP(within timeout: Duration = .seconds(60)) async throws -> TCPPacket? {
            guard let ip = try await outbox.next(within: timeout) else { return nil }
            return TCPPacket.parse(ip.payload, sourceIP: ip.source, destinationIP: ip.destination, validateChecksum: true)
        }
    }

    /// Accepts connections and, if given data, sends it at once.
    private final class ServerHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let greeting: Data
        let onRead: @Sendable (Int) -> Void
        init(greeting: Data, onRead: @escaping @Sendable (Int) -> Void) {
            self.greeting = greeting
            self.onRead = onRead
        }
        func channelActive(context: ChannelHandlerContext) {
            if !greeting.isEmpty {
                context.channel.writeAndFlush(ByteBuffer(bytes: greeting), promise: nil)
            }
        }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            onRead(unwrapInboundIn(data).readableBytes)
        }
    }

    private func tcpServer(
        greeting: Data = Data(),
        reads: Bool = true,
        onAccept: @escaping @Sendable (any Channel) -> Void = { _ in },
        onRead: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws -> (channel: any Channel, port: UInt16) {
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelOption(ChannelOptions.autoRead, value: reads)
            .childChannelInitializer { child in
                onAccept(child)
                return child.pipeline.addHandler(ServerHandler(greeting: greeting, onRead: onRead))
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return (channel, UInt16(channel.localAddress!.port!))
    }

    private final class Locked<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value { lock.withLock { stored } }
        func update(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
    }

    // MARK: - Slow and quiet connections

    @Test("Nothing is sent twice over a slow line that loses nothing")
    func slowLine() async throws {
        // The engine's retransmission timer runs on real time. When the machine stops this process for
        // about a second, an acknowledgement is late and sending again is right, so a run with such a
        // pause proves nothing either way.
        for attempt in 1...6 {
            let longestPause = Locked(Duration.zero)
            let watcher = Task {
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                    let now = ContinuousClock.now
                    let pause = last.duration(to: now)
                    longestPause.update { $0 = max($0, pause) }
                    last = now
                }
            }
            defer { watcher.cancel() }
            let resent = try await segmentsSentAgainOverSlowLine()
            if resent > 0, longestPause.value > .milliseconds(200), attempt < 6 { continue }
            #expect(resent == 0, "Longest pause: \(longestPause.value)")
            return
        }
    }

    /// Receive 8,000 bytes as over a 9,600 bps modem. Returns how many segments came out of turn.
    private func segmentsSentAgainOverSlowLine() async throws -> Int {
        let total = 8_000
        let (server, port) = try await tcpServer(greeting: Data(repeating: 7, count: total))
        let harness = await Harness(ports: [port])
        await harness.sendTCP(to: port, [.syn], seq: 100)
        let synAck = try #require(try await harness.nextTCP())
        let start = synAck.sequenceNumber &+ 1
        var expected = start
        await harness.sendTCP(to: port, [.ack], seq: 101, ack: expected)
        var outOfTurn = 0
        while Int(expected &- start) < total {
            let segment = try #require(try await harness.nextTCP())
            guard !segment.payload.isEmpty else { continue }
            // Ten bits for each byte.
            try await Task.sleep(for: .milliseconds((segment.payload.count + 40) * 10_000 / 9_600))
            if segment.sequenceNumber == expected {
                expected &+= UInt32(segment.payload.count)
            } else {
                outOfTurn += 1
            }
            await harness.sendTCP(to: port, [.ack], seq: 101, ack: expected)
        }
        await harness.nat.stop()
        try await server.close()
        return outOfTurn
    }

    @Test("Keep-alive probes and a repeated FIN are answered")
    func oldSegmentsAreAcknowledged() async throws {
        let (server, port) = try await tcpServer()
        let harness = await Harness(ports: [port])
        await harness.sendTCP(to: port, [.syn], seq: 100)
        let ack = try #require(try await harness.nextTCP()).sequenceNumber &+ 1
        await harness.sendTCP(to: port, [.ack], seq: 101, ack: ack)

        await harness.sendTCP(to: port, [.ack], seq: 100, ack: ack)
        #expect(try await harness.nextTCP()?.acknowledgmentNumber == 101)
        await harness.sendTCP(to: port, [.ack], seq: 101, ack: ack)
        #expect(try await harness.nextTCP(within: .milliseconds(100)) == nil)

        await harness.sendTCP(to: port, [.fin, .ack], seq: 101, ack: ack)
        #expect(try await harness.nextTCP()?.acknowledgmentNumber == 102)
        await harness.sendTCP(to: port, [.fin, .ack], seq: 101, ack: ack)
        #expect(try await harness.nextTCP()?.acknowledgmentNumber == 102)
        await harness.nat.stop()
        try await server.close()
    }

    // MARK: - TCP flow control

    @Test("A closed window gets one-byte probes, and the transfer goes on when it opens")
    func zeroWindow() async throws {
        let message = Data((0..<6000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let (server, port) = try await tcpServer(greeting: message)
        let harness = await Harness(ports: [port])

        await harness.sendTCP(to: port, [.syn], seq: 100, window: 536)
        let synAck = try #require(try await harness.nextTCP())
        var expected = synAck.sequenceNumber &+ 1
        var received = Data()
        await harness.sendTCP(to: port, [.ack], seq: 101, ack: expected, window: 536)

        // Take the first segment and close the window.
        let first = try #require(try await harness.nextTCP())
        #expect(first.sequenceNumber == expected)
        #expect(first.payload.count <= 536)
        received += first.payload
        expected &+= UInt32(first.payload.count)
        await harness.sendTCP(to: port, [.ack], seq: 101, ack: expected, window: 0)

        var probes = 0
        let closedUntil = ContinuousClock.now + .seconds(2)
        // A busy machine can stand still for longer than that, so the first probe gets more time.
        let giveUp = closedUntil + .seconds(60)
        while ContinuousClock.now < (probes == 0 ? giveUp : closedUntil) {
            guard let segment = try await harness.nextTCP(within: .milliseconds(100)) else { continue }
            #expect(!segment.flags.contains(.rst))
            #expect(segment.payload.count <= 1)
            probes += 1
            await harness.sendTCP(to: port, [.ack], seq: 101, ack: expected, window: 0)
        }
        #expect((1...4).contains(probes))

        await harness.sendTCP(to: port, [.ack], seq: 101, ack: expected, window: 4096)
        while received.count < message.count {
            let segment = try #require(try await harness.nextTCP())
            if segment.sequenceNumber == expected {
                received += segment.payload
                expected &+= UInt32(segment.payload.count)
            }
            await harness.sendTCP(to: port, [.ack], seq: 101, ack: expected, window: 4096)
        }
        #expect(received == message)
        await harness.nat.stop()
        try await server.close()
    }

    /// Mac OS 8.1 loses most of a burst that fills its window. One segment per retransmission timer
    /// (RFC 5681 sections 3.1 and 3.2, RFC 6582) would take minutes for this transfer.
    @Test("Lost segments are sent again without waiting for a timer each time")
    func lossRecovery() async throws {
        let message = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let (server, port) = try await tcpServer(greeting: message)
        let harness = await Harness(ports: [port])

        await harness.sendTCP(to: port, [.syn], seq: 100, window: 32_768)
        let synAck = try #require(try await harness.nextTCP())
        var expected = synAck.sequenceNumber &+ 1
        await harness.sendTCP(to: port, [.ack], seq: 101, ack: expected, window: 32_768)

        // This Mac keeps no segments that arrive after a gap.
        var received = Data()
        var highest = expected
        var fresh = 0
        let deadline = ContinuousClock.now + .seconds(60)
        while received.count < message.count, ContinuousClock.now < deadline {
            let segment = try #require(try await harness.nextTCP())
            if Int32(bitPattern: segment.sequenceNumber &- highest) >= 0 {
                highest = segment.sequenceNumber &+ UInt32(segment.payload.count)
                fresh += 1
                if fresh.isMultiple(of: 20) { continue }
            }
            if segment.sequenceNumber == expected {
                received += segment.payload
                expected &+= UInt32(segment.payload.count)
            }
            await harness.sendTCP(to: port, [.ack], seq: 101, ack: expected, window: 32_768)
        }
        #expect(received == message)
        await harness.nat.stop()
        try await server.close()
    }

    @Test("A host that does not read closes the window offered to the Mac, and reopens it")
    func hostBackpressure() async throws {
        let accepted = Locked<(any Channel)?>(nil)
        let taken = Locked(0)
        let (server, port) = try await tcpServer(
            reads: false,
            onAccept: { child in accepted.update { $0 = child } },
            onRead: { count in taken.update { $0 += count } }
        )
        let harness = await Harness(ports: [port], mss: 1460)
        await harness.sendTCP(to: port, [.syn], seq: 100)
        let synAck = try #require(try await harness.nextTCP())
        let ack = synAck.sequenceNumber &+ 1
        await harness.sendTCP(to: port, [.ack], seq: 101, ack: ack)

        var seq: UInt32 = 101
        var window = Int(synAck.windowSize)
        let segment = Data(repeating: 7, count: 1400)
        let limit = 64 << 20
        while window >= segment.count, Int(seq) < limit {
            await harness.sendTCP(to: port, [.ack, .psh], seq: seq, ack: ack, payload: segment)
            seq &+= UInt32(segment.count)
            var answer = try #require(try await harness.nextTCP())
            while answer.acknowledgmentNumber != seq { answer = try #require(try await harness.nextTCP()) }
            window = Int(answer.windowSize)
        }
        #expect(Int(seq) < limit, "The window never closed")

        try await #require(accepted.value).setOption(ChannelOptions.autoRead, value: true).get()
        while window < 16_384 {
            window = Int(try #require(try await harness.nextTCP()).windowSize)
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while taken.value < Int(seq) - 101, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(taken.value == Int(seq) - 101)
        await harness.nat.stop()
        try await server.close()
    }

    @Test("A UDP connection ends when the system refuses to send, so that the next packet gets a new one")
    func refusedUDP() async throws {
        let harness = await Harness(ports: [])
        // No system sends to port 0. After "no route to host", which macOS answers for 255.255.255.255, SwiftNIO
        // leaves the socket open, and it goes on working.
        for _ in 0..<3 {
            await harness.sendUDP(to: 0, at: IPv4Address(192, 0, 2, 1), "hi")
            #expect(await harness.nat.snapshot().udpPacketsForwarded > 0)
            #expect(await eventually(within: .seconds(60)) { await harness.nat.snapshot().activeUDPFlows == 0 })
        }
        await harness.nat.stop()
    }

    // MARK: - DNS

    @Test("Without a chosen DNS server, Macs ask the gateway, which follows this computer's server")
    func systemDNS() async throws {
        let server = Locked(IPv4Address(10, 0, 0, 1))
        let nat = UserspaceNATEngine(
            gatewayIP: Self.gateway, dnsServer: nil, systemDNSServer: { server.value }, emitIPv4: { _ in }
        )
        #expect(await nat.currentDNSServer() == IPv4Address(10, 0, 0, 1))
        server.update { $0 = IPv4Address(172, 16, 0, 1) }
        #expect(await eventually(within: .seconds(60)) { await nat.currentDNSServer() == IPv4Address(172, 16, 0, 1) })
        await nat.stop()

        func forMacs(_ dns: String?) async throws -> IPv4Address {
            let configuration = try MacIPGatewayConfiguration.build(dnsServer: dns)
            return await MacIPGateway(
                io: LToUDPService(bus: LToUDPPacketBus()), interface: "ltoudp", configuration: configuration
            ).dnsServerForMacs
        }
        #expect(try await forMacs(nil) == IPv4Address(192, 168, 199, 1))
        #expect(try await forMacs(" ") == IPv4Address(192, 168, 199, 1))
        #expect(try await forMacs("9.9.9.9") == IPv4Address(9, 9, 9, 9))
    }

    @Test("This computer may ask a DNS server on itself, other computers may not")
    func localDNSServer() throws {
        let file = NSTemporaryDirectory() + "resolv-\(UUID().uuidString).conf"
        defer { try? FileManager.default.removeItem(atPath: file) }
        try "# systemd-resolved\nnameserver 127.0.0.53\nsearch example.com\n".write(toFile: file, atomically: true, encoding: .utf8)
        #expect(SystemDNSResolver.firstServer(in: file, orOnThisComputer: true) == IPv4Address(127, 0, 0, 53))
        #expect(SystemDNSResolver.firstServer(in: file) == nil)
    }

    // MARK: - Ping

    @Test("Only the answer to this ping counts")
    func pingAnswers() {
        let data = Data("abcdefgh".utf8)
        let request = ICMPPacket(
            type: ICMPPacket.typeEchoRequest, code: 0, identifier: 7, sequence: 3, payload: data
        )
        func answer(
            type: UInt8 = ICMPPacket.typeEchoReply, sequence: UInt16 = 3, payload: Data? = nil
        ) -> Data {
            ICMPPacket(type: type, code: 0, identifier: 7, sequence: sequence, payload: payload ?? data).serialize()
        }
        func accepted(_ received: Data) -> Data? { UserspaceNATEngine.echoAnswer(in: received, to: request) }
        #expect(accepted(answer()) == data)
        #expect(accepted(answer(payload: data.prefix(4))) == data.prefix(4))
        #expect(accepted(answer(sequence: 2)) == nil)
        #expect(accepted(answer(payload: Data("zzzzzzzz".utf8))) == nil)
        #expect(accepted(answer(type: ICMPPacket.typeEchoRequest)) == nil)
        #expect(accepted(Data([0, 0, 0])) == nil)
    }

    @Test("Acknowledging data early does not pile up packets for a slow line")
    func earlyAcknowledgements() async throws {
        let (server, port) = try await tcpServer(greeting: Data(count: 4 << 20))
        // Nothing leaves while the gate is shut, like a line that is much slower than the server.
        let (gate, openGate) = AsyncStream<Void>.makeStream()
        let taken = Locked(0), first = Locked<UInt32?>(nil)
        let nat = UserspaceNATEngine(
            gatewayIP: Self.gateway, dnsServer: Self.gateway, maxTCPMSS: 536, enableICMPProxy: false,
            hostServices: .standard(adding: [port]),
            emitIPv4: { data in
                guard let ip = IPv4Packet.parse(data, validateChecksum: false),
                      let tcp = TCPPacket.parse(ip.payload, sourceIP: ip.source, destinationIP: ip.destination, validateChecksum: false)
                else { return }
                if tcp.flags.contains(.syn) { return first.update { $0 = tcp.sequenceNumber &+ 1 } }
                taken.update { $0 += tcp.payload.count }
                for await _ in gate {}
            }
        )
        await nat.start()
        func send(_ flags: TCPFlags, seq: UInt32, ack: UInt32) async {
            let segment = TCPPacket(
                sourcePort: 2000, destinationPort: port, sequenceNumber: seq, acknowledgmentNumber: ack, flags: flags,
                windowSize: 65_535, options: Data(), payload: Data()
            )
            await nat.handleInboundPacket(IPv4Packet(
                identification: 1, ttl: 64, protocolNumber: IPProtocol.tcp.rawValue, source: Self.client, destination: Self.gateway,
                payload: segment.serialize(sourceIP: Self.client, destinationIP: Self.gateway)
            ))
        }
        await send([.syn], seq: 100, ack: 0)
        let deadline = ContinuousClock.now + .seconds(60)
        while first.value == nil, .now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        var ack = try #require(first.value)
        let start = ack
        var most = 0
        // The server's first data can take longer than the whole loop below.
        while await nat.queueState(ofClientPort: 2000)?.nextSequence == start, .now < deadline {
            await send([.ack], seq: 101, ack: start)
            try await Task.sleep(for: .milliseconds(2))
        }
        for _ in 0..<3000 {
            // Everything that the gateway has made into packets, although none has arrived.
            ack = await nat.queueState(ofClientPort: 2000)?.nextSequence ?? ack
            await send([.ack], seq: 101, ack: ack)
            most = max(most, await nat.queueState(ofClientPort: 2000)?.bytes ?? 0)
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(taken.value <= 536)
        #expect(ack != start)
        #expect(most <= UserspaceNATEngine.maxQueuedTCPBytes + 2048)
        openGate.finish()
        await nat.stop()
        try await server.close()
    }

    // MARK: - Isolation

    @Test("A new connection with reused ports is not ended by the old one's socket")
    func portReuse() async throws {
        let (server, port) = try await tcpServer()
        let harness = await Harness(ports: [port])
        for round in UInt32(1)...30 {
            let seq = round * 10_000
            await harness.sendTCP(to: port, [.syn], seq: seq)
            let synAck = try #require(try await harness.nextTCP())
            #expect(synAck.flags == [.syn, .ack])
            await harness.sendTCP(to: port, [.ack], seq: seq + 1, ack: synAck.sequenceNumber &+ 1)
            #expect(try await harness.nextTCP(within: .milliseconds(10)) == nil)
            await harness.sendTCP(to: port, [.rst], seq: seq + 1)
        }
        await harness.nat.stop()
        try await server.close()
    }

    @Test("The Mac is told when an idle connection is dropped")
    func idleConnectionIsReset() async throws {
        let (server, port) = try await tcpServer()
        let harness = await Harness(ports: [port])
        await harness.sendTCP(to: port, [.syn], seq: 100)
        let synAck = try #require(try await harness.nextTCP())
        await harness.sendTCP(to: port, [.ack], seq: 101, ack: synAck.sequenceNumber &+ 1)
        #expect(try await harness.nextTCP(within: .milliseconds(300)) == nil)
        await harness.nat.setTCPIdleTimeout(0)
        let reset = try #require(try await harness.nextTCP())
        #expect(reset.flags.contains(.rst))
        #expect(reset.sequenceNumber == synAck.sequenceNumber &+ 1) // RFC 9293 section 3.10.7.4
        await harness.nat.stop()
        try await server.close()
    }

    @Test("Silent connections make room for new ones once a client is at its limit")
    func silentConnectionsMakeRoom() async throws {
        let (server, port) = try await tcpServer()
        let harness = await Harness(ports: [port])
        await harness.nat.setTCPEvictableAfter(0)
        let limit = UserspaceNATEngine.maxTCPFlowsPerClient
        for offset in 0..<limit {
            await harness.sendTCP(to: port, from: UInt16(4000 + offset), [.syn], seq: 1)
        }
        for _ in 0..<limit { #expect(try await harness.nextTCP()?.flags == [.syn, .ack]) }
        await harness.sendTCP(to: port, from: 5000, [.syn], seq: 1)
        // One old connection is reset, and the new one opened.
        var opened: Set<UInt16> = []
        var reset: Set<UInt16> = []
        while !opened.contains(5000) || reset.isEmpty {
            let packet = try #require(try await harness.nextTCP())
            if packet.flags.contains(.rst) { reset.insert(packet.destinationPort) } else { opened.insert(packet.destinationPort) }
        }
        #expect(!reset.contains(5000))
        await harness.nat.stop()
        try await server.close()
    }

    @Test("Data that is sent again in other pieces does not block later data")
    func overlappingSegments() async throws {
        let received = Locked(0)
        let (server, port) = try await tcpServer(onRead: { count in received.update { $0 += count } })
        let harness = await Harness(ports: [port])
        await harness.sendTCP(to: port, [.syn], seq: 100)
        let ack = try #require(try await harness.nextTCP()).sequenceNumber &+ 1
        await harness.sendTCP(to: port, [.ack], seq: 101, ack: ack)
        var next: UInt32 = 101
        // Every round leaves a segment behind in the buffer that starts before the data sent next.
        for _ in 0..<40 {
            await harness.sendTCP(to: port, [.ack], seq: next + 10, ack: ack, payload: Data(count: 10))
            await harness.sendTCP(to: port, [.ack], seq: next, ack: ack, payload: Data(count: 15))
            next += 20
        }
        while received.value < 800 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(received.value == 800)
        await harness.nat.stop()
        try await server.close()
    }

    @Test("A server that floods a slow link is limited, and its datagrams stay in order")
    func udpFlood() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        final class Flooder: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = AddressedEnvelope<ByteBuffer>
            typealias OutboundOut = AddressedEnvelope<ByteBuffer>
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                let client = unwrapInboundIn(data).remoteAddress
                for number in 0..<UInt16(1_000) {
                    context.writeAndFlush(wrapOutboundOut(.init(remoteAddress: client, data: ByteBuffer(integer: number))), promise: nil)
                }
            }
        }
        let server = try await DatagramBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(Flooder()) }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = UInt16(server.localAddress!.port!)
        let received = Locked<[UInt16]>([])
        let nat = UserspaceNATEngine(
            gatewayIP: Self.gateway, dnsServer: IPv4Address(1, 1, 1, 1), enableICMPProxy: false,
            hostServices: .standard(adding: [port]),
            emitIPv4: { packet in
                received.update { $0.append(UInt16(packet[packet.count - 2]) << 8 | UInt16(packet[packet.count - 1])) }
                try? await Task.sleep(for: .milliseconds(5))
            }
        )
        await nat.start()
        await nat.handleInboundPacket(IPv4Packet(
            identification: 1, ttl: 64, protocolNumber: IPProtocol.udp.rawValue, source: Self.client, destination: Self.gateway,
            payload: UDPPacket(sourcePort: 3000, destinationPort: port, payload: Data([1]))
                .serialize(sourceIP: Self.client, destinationIP: Self.gateway)
        ))
        var last = -1
        while received.value.count != last || last == 0 {
            last = received.value.count
            try await Task.sleep(for: .milliseconds(500))
        }
        #expect(received.value == received.value.sorted())
        #expect((1...500).contains(received.value.count))
        await nat.stop()
        try await server.close()
    }

    @Test("UDP replies are only taken from the server that was asked")
    func udpSender() async throws {
        final class Receiver: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = AddressedEnvelope<ByteBuffer>
            let clientAddress: EventLoopPromise<SocketAddress>
            init(_ promise: EventLoopPromise<SocketAddress>) { clientAddress = promise }
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                clientAddress.succeed(unwrapInboundIn(data).remoteAddress)
            }
        }
        let group = MultiThreadedEventLoopGroup.singleton
        let promise = group.next().makePromise(of: SocketAddress.self)
        let server = try await DatagramBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(Receiver(promise)) }
            .bind(host: "127.0.0.1", port: 0).get()
        let stranger = try await DatagramBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let port = UInt16(server.localAddress!.port!)
        let harness = await Harness(ports: [port])

        await harness.sendUDP(to: port, "question")
        let natAddress = try await promise.futureResult.get()
        try await stranger.writeAndFlush(AddressedEnvelope(remoteAddress: natAddress, data: ByteBuffer(string: "forged")))
        try await Task.sleep(for: .milliseconds(50))
        try await server.writeAndFlush(AddressedEnvelope(remoteAddress: natAddress, data: ByteBuffer(string: "answer")))

        let reply = try #require(try await harness.outbox.next())
        let udp = try #require(UDPPacket.parse(reply.payload, sourceIP: reply.source, destinationIP: reply.destination, validateChecksum: true))
        #expect(udp.payload == Data("answer".utf8))
        await harness.nat.stop()
        try await server.close()
        try await stranger.close()
    }

    @Test("A large UDP reply arrives whole", arguments: [2_049, 8_192, 60_000])
    func largeUDPReply(size: Int) async throws {
        final class Server: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = AddressedEnvelope<ByteBuffer>
            typealias OutboundOut = AddressedEnvelope<ByteBuffer>
            let size: Int
            init(size: Int) { self.size = size }
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                let reply = ByteBuffer(repeating: 7, count: size)
                context.writeAndFlush(
                    wrapOutboundOut(AddressedEnvelope(remoteAddress: unwrapInboundIn(data).remoteAddress, data: reply)), promise: nil
                )
            }
        }
        let server = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            // macOS refuses a datagram larger than the socket's send buffer, which is 9,216 bytes by default.
            .channelOption(.socketOption(.so_sndbuf), value: 65_535)
            .channelInitializer { $0.pipeline.addHandler(Server(size: size)) }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = UInt16(server.localAddress!.port!)
        let harness = await Harness(ports: [port])
        await harness.sendUDP(to: port, "question")
        let reply = try #require(try await harness.outbox.next())
        let udp = try #require(UDPPacket.parse(reply.payload, sourceIP: reply.source, destinationIP: reply.destination, validateChecksum: true))
        #expect(udp.payload == Data(repeating: 7, count: size))
        await harness.nat.stop()
        try await server.close()
    }

    // MARK: - Host access

    @Test("Only AfterTalk's own ports are reachable on the host, and no host-only address is")
    func hostAccess() async throws {
        let accepted = Locked(0)
        let (server, port) = try await tcpServer(onAccept: { _ in accepted.update { $0 += 1 } })
        let harness = await Harness(ports: [])
        for remote in [Self.gateway, .loopback, IPv4Address(127, 1, 2, 3), IPv4Address(169, 254, 169, 254), IPv4Address(0, 0, 0, 0)] {
            await harness.sendTCP(to: port, at: remote, [.syn], seq: 100)
            let answer = try #require(try await harness.nextTCP())
            #expect(answer.flags == [.rst, .ack])
            #expect(answer.acknowledgmentNumber == 101)
            await harness.sendUDP(to: port, at: remote, "x")
        }
        #expect(accepted.value == 0)
        let stats = await harness.nat.snapshot()
        #expect(stats.activeTCPConnections == 0)
        #expect(stats.activeUDPFlows == 0)

        let standard = NATHostServices.standard
        #expect(standard.tcpPorts.isSuperset(of: [515, 548, 1984]))
        #expect(standard.udpPorts.contains(123))
        #expect(try MacIPGatewayConfiguration.build(additionalHostPorts: [8080]).hostServices.tcpPorts.contains(8080))
        await harness.nat.stop()
        try await server.close()
    }

    @Test("One client gets a limited number of flows")
    func flowLimits() async throws {
        let (server, port) = try await tcpServer()
        let harness = await Harness(ports: [port])
        let limit = UserspaceNATEngine.maxTCPFlowsPerClient
        for offset in 0..<limit + 5 {
            await harness.sendTCP(to: port, from: UInt16(4000 + offset), [.syn], seq: 1)
        }
        var (opened, refused) = (0, 0)
        while opened + refused < limit + 5 {
            let answer = try #require(try await harness.nextTCP())
            if answer.flags.contains(.rst) { refused += 1 } else if answer.sequenceNumber != 0 { opened += 1 }
        }
        #expect(opened == limit)
        #expect(refused == 5)

        for offset in 0..<UserspaceNATEngine.maxUDPFlowsPerClient + 5 {
            await harness.nat.handleInboundPacket(IPv4Packet(
                identification: 1, ttl: 64, protocolNumber: IPProtocol.udp.rawValue, source: Self.client, destination: Self.gateway,
                payload: UDPPacket(sourcePort: UInt16(5000 + offset), destinationPort: port, payload: Data())
                    .serialize(sourceIP: Self.client, destinationIP: Self.gateway)
            ))
        }
        #expect(await harness.nat.snapshot().activeUDPFlows == UserspaceNATEngine.maxUDPFlowsPerClient)
        await harness.nat.stop()
        try await server.close()
    }

    // MARK: - Gateway

    actor TestIO: AppleTalkDatagramIO {
        struct Refused: Error {}
        private let inbox = DatagramQueue(capacity: 64)
        private var sent: [(destination: AppleTalkAddress, type: UInt8, payload: Data)] = []
        private let refusesAddress: Bool
        private(set) var isOpen = false

        init(refusesAddress: Bool = false) { self.refusesAddress = refusesAddress }
        func open(interface: String, promiscuous: Bool) async throws { isOpen = true }
        func close() async {
            isOpen = false
            inbox.close()
        }
        func setLocalAddress(network: UInt16, node: UInt8) async throws {
            if refusesAddress { throw Refused() }
        }
        func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
            sent.append((destination, protocolType, payload))
        }
        func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
        func readDDP() async throws -> AppleTalkDatagram? { try await inbox.pop() }

        func receive(from node: UInt8, on network: UInt16 = 1, type: UInt8, _ payload: Data) {
            inbox.push(AppleTalkDatagram(
                sourceNet: network, sourceNode: node, sourceSocket: 72,
                destinationNet: 1, destinationNode: 100, destinationSocket: 72,
                protocolType: type, payload: payload
            ))
        }

        /// A router's list of networks, which it broadcasts on its cable.
        func receiveRouteBroadcast(from node: UInt8, _ networks: [(number: UInt8, distance: UInt8)]) {
            inbox.push(AppleTalkDatagram(
                sourceNet: 1, sourceNode: node, sourceSocket: 1,
                destinationNet: 0, destinationNode: 0xFF, destinationSocket: 1, protocolType: 1,
                payload: Data([0, 1, 8, node, 0, 1, 0x80, 0, 1, 0x82] + networks.flatMap { [0, $0.number, 0x80 | $0.distance, 0, $0.number, 0x82] })
            ))
        }

        /// Waits until `count` datagrams of `type` were sent to `node`.
        nonisolated func payloads(to node: UInt8, type: UInt8, count: Int) async throws -> [Data] {
            // A stalled macOS runner can freeze the whole process for more than 10 seconds.
            let deadline = ContinuousClock.now + .seconds(60)
            var found: [Data] = []
            while ContinuousClock.now < deadline {
                found = await sentPayloads(to: node, type: type)
                if found.count >= count { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            return found
        }
        func sentPayloads(to node: UInt8, type: UInt8) -> [Data] {
            sent.filter { $0.destination.node == node && $0.type == type }.map(\.payload)
        }
    }

    private static let address = AppleTalkAddress(network: 1, node: 100, socket: 72)

    @Test("A slow name lookup does not hold up other requests")
    func slowNameLookup() async throws {
        let io = TestIO()
        // The lookup ends only when the test says so, so a slow machine cannot change the result.
        let (lookupMayEnd, endLookup) = AsyncStream<Void>.makeStream()
        let gateway = MacIPGateway(
            io: io, interface: "test", localAddress: Self.address,
            hostnameResolver: { _ in
                for await _ in lookupMayEnd {}
                return IPv4Address(10, 1, 2, 3)
            }
        )
        try await gateway.start()
        await io.receive(from: 5, type: DDPConstants.protocolATP, ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: MacIPConstants.atpUserBytes,
            payload: KIPControlMessage.encodeRequest(opcode: .ipName, hostname: "slow.example"),
            exactlyOnce: false,
            bitmap: 0x01
        ))
        await io.receive(from: 6, type: DDPConstants.protocolATP, ATPPacketBuilder.requestPacket(
            transactionID: 2,
            userBytes: MacIPConstants.atpUserBytes,
            payload: KIPControlMessage.encodeRequest(opcode: .ipAssign),
            exactlyOnce: false,
            bitmap: 0x01
        ))
        #expect(try await io.payloads(to: 6, type: DDPConstants.protocolATP, count: 1).count == 1)
        #expect(await io.sentPayloads(to: 5, type: DDPConstants.protocolATP).isEmpty)

        endLookup.finish()
        let answer = try #require(try await io.payloads(to: 5, type: DDPConstants.protocolATP, count: 1).first)
        let atp = try #require(ATPHeader(data: answer))
        #expect(KIPControlMessage.parse(atp.payload)?.ipAddress == IPv4Address(10, 1, 2, 3))
        await gateway.stop()
    }

    @Test("Only Macs on this cable and on one next to it are served")
    func onlyNearMacs() async throws {
        let io = TestIO()
        let gateway = MacIPGateway(io: io, interface: "test", localAddress: Self.address)
        try await gateway.start()
        await io.receiveRouteBroadcast(from: 200, [(2, 0), (3, 1)])
        // For another router, the cable next door is further away.
        await io.receiveRouteBroadcast(from: 201, [(2, 1)])
        let ping = ICMPPacket(type: ICMPPacket.typeEchoRequest, identifier: 1, sequence: 1, payload: Data()).serialize()
        // The last one is answered, so those before it have been looked at.
        for (node, network) in [(UInt8(31), UInt16(3)), (32, 300), (21, 2), (20, 1)] {
            await io.receive(from: node, on: network, type: DDPConstants.protocolATP, ATPPacketBuilder.requestPacket(
                transactionID: UInt16(node), userBytes: MacIPConstants.atpUserBytes,
                payload: KIPControlMessage.encodeRequest(opcode: .ipAssign), exactlyOnce: false, bitmap: 0x01
            ))
            await io.receive(from: node, on: network, type: MacIPConstants.ddpProtocolIP, IPv4Packet(
                identification: 1, protocolNumber: IPProtocol.icmp.rawValue, source: IPv4Address(192, 168, 199, node),
                destination: Self.gateway, payload: ping
            ).serialize())
        }
        for type in [DDPConstants.protocolATP, MacIPConstants.ddpProtocolIP] {
            #expect(try await io.payloads(to: 20, type: type, count: 1).count == 1)
            #expect(try await io.payloads(to: 21, type: type, count: 1).count == 1)
            #expect(await io.sentPayloads(to: 31, type: type).isEmpty)
            #expect(await io.sentPayloads(to: 32, type: type).isEmpty)
        }
        #expect(Set(await gateway.snapshot().leases.map(\.appleTalkAddress.node)) == [20, 21])
        await gateway.stop()
    }

    @Test("A fragmented datagram between two Macs arrives as fragments within the MTU")
    func fragmentsBetweenMacs() async throws {
        let io = TestIO()
        let gateway = MacIPGateway(io: io, interface: "test", localAddress: Self.address)
        try await gateway.start()
        let (macA, macB) = (IPv4Address(192, 168, 199, 20), IPv4Address(192, 168, 199, 21))
        // The gateway learns both Macs from their traffic.
        let ping = ICMPPacket(type: ICMPPacket.typeEchoRequest, identifier: 1, sequence: 1, payload: Data()).serialize()
        for (node, ip) in [(UInt8(20), macA), (21, macB)] {
            await io.receive(from: node, type: MacIPConstants.ddpProtocolIP, IPv4Packet(
                identification: 1, protocolNumber: IPProtocol.icmp.rawValue, source: ip, destination: Self.gateway, payload: ping
            ).serialize())
        }
        #expect(try await io.payloads(to: 21, type: MacIPConstants.ddpProtocolIP, count: 1).count == 1)

        let payload = Data((0..<1500).map { UInt8(truncatingIfNeeded: $0) })
        let packet = IPv4Packet(identification: 9, protocolNumber: IPProtocol.udp.rawValue, source: macA, destination: macB, payload: payload)
        let fragments = packet.fragment()
        for fragment in fragments {
            await io.receive(from: 20, type: MacIPConstants.ddpProtocolIP, fragment)
        }
        let delivered = try await io.payloads(to: 21, type: MacIPConstants.ddpProtocolIP, count: 4).dropFirst()
        #expect(delivered.allSatisfy { $0.count <= MacIPMTU.defaultMTU })
        var reassembler = IPv4Reassembler()
        let complete = delivered.compactMap { IPv4Packet.parse($0, validateChecksum: true).flatMap { reassembler.process($0) } }
        #expect(complete.map(\.payload) == [payload])
        await gateway.stop()
    }

    @Test("Parts that overlap to more than a whole packet are dropped")
    func overlappingFragments() {
        func part(at offset: Int, more: Bool = true) -> IPv4Packet {
            IPv4Packet(
                identification: 9, moreFragments: more, fragmentOffsetBytes: offset, protocolNumber: IPProtocol.udp.rawValue,
                source: IPv4Address(10, 0, 0, 1), destination: IPv4Address(10, 0, 0, 2), payload: Data(count: 1480)
            )
        }
        var reassembler = IPv4Reassembler(maxReassembledSize: 16_384)
        for index in 0..<12 { #expect(reassembler.process(part(at: index * 8)) == nil) }
        #expect(reassembler.process(part(at: 1480, more: false)) == nil)
        // The same part again is not counted twice.
        var repeated = IPv4Reassembler(maxReassembledSize: 16_384)
        for _ in 0..<20 { #expect(repeated.process(part(at: 0)) == nil) }
        #expect(repeated.process(part(at: 1480, more: false))?.payload.count == 2960)
    }

    @Test("Small parts sent again and again cost no more than their size")
    func repeatedFragments() {
        func part(_ id: UInt16, at offset: Int, count: Int, more: Bool = true) -> IPv4Packet {
            IPv4Packet(
                identification: id, moreFragments: more, fragmentOffsetBytes: offset, protocolNumber: IPProtocol.udp.rawValue,
                source: IPv4Address(10, 0, 0, 1), destination: IPv4Address(10, 0, 0, 2), payload: Data(count: count)
            )
        }
        var reassembler = IPv4Reassembler()
        // The end comes first, and one part is missing until the last moment.
        #expect(reassembler.process(part(1, at: 8000, count: 8, more: false)) == nil)
        for index in 1..<1000 { #expect(reassembler.process(part(1, at: index * 8, count: 8)) == nil) }
        let elapsed = ContinuousClock().measure {
            for index in 0..<50_000 { _ = reassembler.process(part(1, at: 8 + index % 999 * 8, count: 8)) }
        }
        // Milliseconds normally. Putting the whole packet together each time takes minutes.
        #expect(elapsed < .seconds(20))
        #expect(reassembler.process(part(1, at: 0, count: 8))?.payload.count == 8008)
    }

    @Test("The gateway does not pass attacks from one Mac on to another")
    func attacksBetweenMacs() async throws {
        let io = TestIO(), log = PacketFirewallLog()
        let gateway = MacIPGateway(io: io, interface: "test", localAddress: Self.address)
        await gateway.setFirewallLog(log)
        try await gateway.start()
        let (macA, macB) = (IPv4Address(192, 168, 199, 20), IPv4Address(192, 168, 199, 21))
        let ping = ICMPPacket(type: ICMPPacket.typeEchoRequest, identifier: 1, sequence: 1, payload: Data(count: 32)).serialize()
        func send(from node: UInt8, _ source: IPv4Address, to destination: IPv4Address, offset: Int = 0) async {
            await io.receive(from: node, type: MacIPConstants.ddpProtocolIP, IPv4Packet(
                identification: 1, fragmentOffsetBytes: offset, protocolNumber: IPProtocol.icmp.rawValue,
                source: source, destination: destination, payload: ping
            ).serialize())
        }
        await send(from: 21, macB, to: Self.gateway)
        #expect(try await io.payloads(to: 21, type: MacIPConstants.ddpProtocolIP, count: 1).count == 1)

        await send(from: 20, macB, to: macB)
        await send(from: 20, macA, to: macB, offset: 65_504)
        await send(from: 20, macA, to: macB)
        // Only the plain ping arrives, and the forged address did not move Mac B's lease to the attacker.
        #expect(try await io.payloads(to: 21, type: MacIPConstants.ddpProtocolIP, count: 2).count == 2)
        #expect(await io.sentPayloads(to: 20, type: MacIPConstants.ddpProtocolIP).isEmpty)
        #expect(Set(log.snapshot().map(\.rule)) == [.sentToItself, .pingOfDeath])
        await gateway.stop()
    }

    /// Records what the gateway hands to it.
    private actor RecordingUplink: MacIPUplink {
        private(set) var packets: [IPv4Packet] = []
        private(set) var isStarted = false
        nonisolated let send: @Sendable (Data) async -> Void

        init(send: @escaping @Sendable (Data) async -> Void) { self.send = send }
        func start() { isStarted = true }
        func stop() { isStarted = false }
        func handleInboundPacket(_ packet: IPv4Packet) { packets.append(packet) }
        func snapshot() -> NATStatsSnapshot { NATStatsSnapshot(activeTCPConnections: 3) }
    }

    @Test("Another uplink gets whole packets, and what it sends reaches the Mac")
    func otherUplink() async throws {
        let io = TestIO()
        let host = AppleTalkSocketHost(io: io, interface: "test", options: .init(address: Self.address))
        _ = try await host.start()
        let uplinks = Mutex<[RecordingUplink]>([])
        let gateway = MacIPGateway(
            node: host, interfaceName: "page", configuration: MacIPGatewayConfiguration(),
            uplink: { send in
                let uplink = RecordingUplink(send: send)
                uplinks.withLock { $0.append(uplink) }
                return uplink
            }
        )
        try await gateway.start()
        let uplink = try #require(uplinks.withLock { $0.first })
        #expect(await uplink.isStarted)

        let mac = IPv4Address(192, 168, 199, 20), server = IPv4Address(10, 1, 2, 3)
        let payload = Data((0..<1500).map { UInt8(truncatingIfNeeded: $0) })
        let request = IPv4Packet(identification: 9, protocolNumber: IPProtocol.udp.rawValue, source: mac, destination: server, payload: payload)
        for fragment in request.fragment() {
            await io.receive(from: 20, type: MacIPConstants.ddpProtocolIP, fragment)
        }
        #expect(await eventually { await !uplink.packets.isEmpty })
        #expect(await uplink.packets.map(\.payload) == [payload])

        await uplink.send(IPv4Packet(
            identification: 1, protocolNumber: IPProtocol.udp.rawValue, source: server, destination: mac, payload: Data([1, 2, 3])
        ).serialize())
        let answer = try #require(await io.sentPayloads(to: 20, type: MacIPConstants.ddpProtocolIP).first)
        #expect(IPv4Packet.parse(answer, validateChecksum: true)?.payload == Data([1, 2, 3]))
        let snapshot = await gateway.snapshot()
        #expect(snapshot.networks.map(\.interface) == ["page"])
        #expect(snapshot.activeTCPConnections == 3)

        await gateway.stop()
        #expect(await !uplink.isStarted)
        await host.stop()
    }

    @Test("A gateway that cannot start closes its transport")
    func failedStart() async throws {
        let io = TestIO(refusesAddress: true)
        let gateway = MacIPGateway(io: io, interface: "test", localAddress: Self.address)
        await #expect(throws: TestIO.Refused.self) { try await gateway.start() }
        #expect(await !io.isOpen)
    }
}

#endif
