// ADSPTransportTests.swift
// AppleTalkCoreTests
//
// End-to-end virtual AppleTalk loopback tests for `ADSPListener` and
// `ADSPConnection` over `AppleTalkNode` + `QueuedFrameDevice`.

import Foundation
import Testing
@testable import AppleTalkCore

/// Virtual Ethernet switch for ADSP end-to-end tests with optional packet fault injection.
final class ADSPTestSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], device: QueuedFrameDevice)] = []
    private var dropPredicate: (@Sendable (Data) -> Bool)?

    func node(_ last: UInt8) -> AppleTalkNode {
        let mac: [UInt8] = [0x02, 0xAD, 0x50, 0x00, 0x00, last]
        let device = QueuedFrameDevice { [weak self] frame in self?.forward(frame, from: mac) }
        lock.withLock { ports.append((mac, device)) }
        return AppleTalkNode(device: device, mac: mac)
    }

    func setDropPredicate(_ predicate: (@Sendable (Data) -> Bool)?) {
        lock.withLock { dropPredicate = predicate }
    }

    private func forward(_ frame: Data, from source: [UInt8]) {
        guard frame.count >= 14 else { return }
        let predicate = lock.withLock { dropPredicate }
        if let predicate, predicate(frame) {
            return
        }
        let destination = Array(frame.prefix(6))
        let multicast = destination[0] & 0x01 != 0
        let targets = lock.withLock {
            ports.filter { $0.mac != source && (multicast || $0.mac == destination) }
        }
        for port in targets {
            port.device.deliver(frame)
        }
    }
}

private func fastADSPConfig(
    receiveBufferSize: UInt16 = 8192,
    probeInterval: Duration = .seconds(5),
    maxProbeRetries: Int = 4
) -> ADSPConfiguration {
    ADSPConfiguration(
        probeInterval: probeInterval,
        maxProbeRetries: maxProbeRetries,
        retransmitInterval: .milliseconds(60),
        openRetryInterval: .milliseconds(80),
        maxOpenRetries: 6,
        attentionRetransmitInterval: .milliseconds(60),
        forwardResetRetransmitInterval: .milliseconds(60),
        closeDrainTimeout: .seconds(2),
        receiveBufferSize: receiveBufferSize,
        maxSendBufferSize: 16384,
        retransmitAdviceThreshold: 2
    )
}

private func receiveExactBytes(
    from conn: ADSPConnection,
    expectedLength: Int
) async throws -> (data: Data, sawEOM: Bool) {
    var collected = Data()
    var sawEOM = false
    while collected.count < expectedLength {
        guard let chunk = try await conn.receive() else {
            break
        }
        collected.append(chunk.data)
        if chunk.eom {
            sawEOM = true
            break
        }
    }
    return (collected, sawEOM)
}

@Suite("ADSP End-to-End Transport", .timeLimit(.minutes(1)))
struct ADSPTransportTests {
    @Test func bidirectionalStreamingAndAttentionLoopback() async throws {
        let lan = ADSPTestSwitch()
        let serverNode = lan.node(1)
        let clientNode = lan.node(2)
        defer { serverNode.close(); clientNode.close() }

        _ = try await serverNode.start()
        _ = try await clientNode.start()

        let config = fastADSPConfig()
        let listener = try await ADSPListener.listen(
            on: serverNode,
            socket: 200,
            nbpName: (object: "EchoADSP", type: "ADSPTest", zone: "*"),
            configuration: config
        )

        // Verify NBP discovery finds the listener's address.
        let found = try await clientNode.lookup(
            object: "EchoADSP",
            type: "ADSPTest",
            zone: "*",
            timeout: .seconds(2),
            interval: .milliseconds(100),
            limit: 1
        )
        let serviceTuple = try #require(found.first)
        let serverAddr = AppleTalkAddress(
            network: serviceTuple.network,
            node: serviceTuple.node,
            socket: serviceTuple.socket
        )

        // Connect client and accept on listener concurrently.
        async let serverAcceptedTask = listener.accept()
        let clientConn = try await ADSPConnection.connect(
            to: serverAddr,
            using: clientNode,
            configuration: config
        )
        let serverConn = try await serverAcceptedTask

        #expect(await clientConn.state == .open)
        #expect(await serverConn.state == .open)

        // Stream multi-kilobyte payloads (> 572 bytes) in BOTH directions simultaneously,
        // plus out-of-band Attention messages in both directions!
        let clientPayload = Data((0..<4096).map { UInt8(($0 * 7) & 0xFF) })
        let serverPayload = Data((0..<3200).map { UInt8(($0 * 13 + 5) & 0xFF) })

        async let serverRead = receiveExactBytes(from: serverConn, expectedLength: clientPayload.count)
        async let clientRead = receiveExactBytes(from: clientConn, expectedLength: serverPayload.count)

        try await clientConn.send(clientPayload, eom: true)
        try await serverConn.send(serverPayload, eom: true)

        let serverGot = try await serverRead
        let clientGot = try await clientRead
        #expect(serverGot.data == clientPayload)
        #expect(serverGot.sawEOM)
        #expect(clientGot.data == serverPayload)
        #expect(clientGot.sawEOM)

        // Out-of-band Attention messages (two in a row to exercise stop-and-wait queueing).
        let attn1 = ADSPAttentionMessage(code: 0x0100, data: Data("break".utf8))
        let attn2 = ADSPAttentionMessage(code: 0x0200, data: Data("sync".utf8))

        let collectServerAttns = Task<[ADSPAttentionMessage], Never> {
            var list: [ADSPAttentionMessage] = []
            for await msg in serverConn.attentionMessages {
                list.append(msg)
                if list.count == 2 { break }
            }
            return list
        }

        async let sendA1: Void = clientConn.sendAttention(code: attn1.code, data: attn1.data)
        async let sendA2: Void = clientConn.sendAttention(code: attn2.code, data: attn2.data)
        try await sendA1
        try await sendA2

        let receivedAttns = await collectServerAttns.value
        #expect(receivedAttns.count == 2)
        #expect(Set(receivedAttns.map(\.code)) == Set([attn1.code, attn2.code]))

        // Clean graceful close: client closes -> server observes EOF (nil).
        await clientConn.close()
        let eof = try await serverConn.receive()
        #expect(eof == nil)

        await serverConn.close()
        await listener.close()
    }

    @Test func listenerMultiplexesMultipleClientsAndHonorsOpenFilter() async throws {
        let lan = ADSPTestSwitch()
        let serverNode = lan.node(1)
        let clientNodeA = lan.node(2)
        let clientNodeB = lan.node(3)
        defer { serverNode.close(); clientNodeA.close(); clientNodeB.close() }

        let serverBase = try await serverNode.start()
        _ = try await clientNodeA.start()
        let blockedBase = try await clientNodeB.start()

        let config = fastADSPConfig()
        let listener = try await ADSPListener.listen(
            on: serverNode,
            socket: 210,
            configuration: config,
            openFilter: { source, _ in
                source.node != blockedBase.node
            }
        )
        let serverAddr = AppleTalkAddress(network: serverBase.network, node: serverBase.node, socket: 210)

        // Blocked node receives OpenDenial.
        await #expect(throws: ADSPError.connectionDenied) {
            _ = try await ADSPConnection.connect(to: serverAddr, using: clientNodeB, configuration: config)
        }

        // Two separate sockets on clientNodeA connect simultaneously to the same listening socket.
        async let accept1 = listener.accept()
        async let accept2 = listener.accept()

        let c1 = try await ADSPConnection.connect(to: serverAddr, using: clientNodeA, configuration: config)
        let c2 = try await ADSPConnection.connect(to: serverAddr, using: clientNodeA, configuration: config)
        let s1 = try await accept1
        let s2 = try await accept2

        #expect(await listener.activeConnectionCount == 2)

        try await c1.send(Data("from-c1".utf8), eom: true)
        try await c2.send(Data("from-c2".utf8), eom: true)

        let r1 = try #require(try await s1.receive())
        let r2 = try #require(try await s2.receive())
        #expect(Set([r1.data, r2.data]) == Set([Data("from-c1".utf8), Data("from-c2".utf8)]))

        await c1.close()
        await c2.close()
        await listener.close()
    }

    @Test func slidingWindowSmallBufferAndPacketLossRecovery() async throws {
        let lan = ADSPTestSwitch()
        let serverNode = lan.node(1)
        let clientNode = lan.node(2)
        defer { serverNode.close(); clientNode.close() }

        let serverBase = try await serverNode.start()
        _ = try await clientNode.start()

        // Tiny 600-byte receive window forces repeated zero-window stalls and resumes.
        let config = fastADSPConfig(receiveBufferSize: 600)
        let listener = try await ADSPListener.listen(on: serverNode, socket: 220, configuration: config)
        let serverAddr = AppleTalkAddress(network: serverBase.network, node: serverBase.node, socket: 220)

        async let acceptedTask = listener.accept()
        let client = try await ADSPConnection.connect(to: serverAddr, using: clientNode, configuration: config)
        let server = try await acceptedTask

        // Drop 2nd and 5th ADSP data packets once to exercise retransmission + out-of-order reassembly.
        final class DropCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var seen = 0
            func next() -> Int {
                lock.withLock {
                    seen += 1
                    return seen
                }
            }
        }
        let counter = DropCounter()
        lan.setDropPredicate { frame in
            guard let decoded = AppleTalkPacketDecoder.decodeFrame(frame),
                  decoded.protocolKind == .adsp,
                  decoded.summary.contains("ADSP Data") else {
                return false
            }
            let n = counter.next()
            // Drop 2nd and 5th data frames only (so retransmits succeed).
            return n == 2 || n == 5
        }

        let payload = Data((0..<3500).map { UInt8(($0 * 11 + 3) & 0xFF) })
        let sendTask = Task {
            try await client.send(payload, eom: true)
            try await client.flush()
        }

        // Read in small 250-byte increments so the 600-byte window repeatedly fills and reopens.
        var received = Data()
        var sawEOM = false
        while !sawEOM {
            guard let chunk = try await server.receive(maxBytes: 250) else { break }
            received.append(chunk.data)
            if chunk.eom { sawEOM = true }
        }

        try await sendTask.value
        #expect(received == payload)
        #expect(sawEOM)

        await client.close()
        await server.close()
        await listener.close()
    }

    @Test func endToEndForwardResetAndProbeTimeout() async throws {
        let lan = ADSPTestSwitch()
        let serverNode = lan.node(1)
        let clientNode = lan.node(2)
        defer { serverNode.close(); clientNode.close() }

        let serverBase = try await serverNode.start()
        _ = try await clientNode.start()

        let config = fastADSPConfig(probeInterval: .milliseconds(80), maxProbeRetries: 3)
        let listener = try await ADSPListener.listen(on: serverNode, socket: 230, configuration: config)
        let serverAddr = AppleTalkAddress(network: serverBase.network, node: serverBase.node, socket: 230)

        async let acceptedTask = listener.accept()
        let client = try await ADSPConnection.connect(to: serverAddr, using: clientNode, configuration: config)
        let server = try await acceptedTask

        // Client sends data that server does NOT read yet, then issues Forward Reset.
        try await client.send(Data("stale-before-reset".utf8))
        try await client.flush()

        let resetNotice = Task<Bool, Never> {
            for await _ in server.forwardResets {
                return true
            }
            return false
        }

        try await client.forwardReset()
        #expect(await resetNotice.value)

        // Fresh data after Forward Reset is delivered cleanly without the stale prefix.
        try await client.send(Data("fresh-after-reset".utf8), eom: true)
        let got = try #require(try await server.receive())
        #expect(got == ADSPReceivedData(data: Data("fresh-after-reset".utf8), eom: true))

        // Blackhole all traffic -> client's probe timer fires 3x and tears down with .connectionTimedOut.
        lan.setDropPredicate { _ in true }
        await #expect(throws: ADSPError.connectionTimedOut) {
            _ = try await client.receive()
        }
        #expect(await client.state == .closed)

        await server.close(abort: true)
        await listener.close()
    }

    @Test func simultaneousOpenBetweenTwoSockets() async throws {
        let lan = ADSPTestSwitch()
        let nodeA = lan.node(1)
        let nodeB = lan.node(2)
        defer { nodeA.close(); nodeB.close() }

        _ = try await nodeA.start()
        _ = try await nodeB.start()

        let sockA = try await nodeA.openSocket(240)
        let sockB = try await nodeB.openSocket(241)
        let config = fastADSPConfig()

        async let connATask = ADSPConnection.connect(
            to: sockB.address,
            over: sockA,
            configuration: config,
            closeIOOnTeardown: true
        )
        async let connBTask = ADSPConnection.connect(
            to: sockA.address,
            over: sockB,
            configuration: config,
            closeIOOnTeardown: true
        )

        let (connA, connB) = try await (connATask, connBTask)
        #expect(await connA.state == .open)
        #expect(await connB.state == .open)

        try await connA.send(Data("ping".utf8), eom: true)
        let got = try #require(try await connB.receive())
        #expect(got == ADSPReceivedData(data: Data("ping".utf8), eom: true))

        await connA.close()
        await connB.close()
    }
}
