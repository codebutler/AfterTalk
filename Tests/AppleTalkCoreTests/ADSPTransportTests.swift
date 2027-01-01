// ADSPTransportTests.swift
// AppleTalkCoreTests
//
// End-to-end virtual AppleTalk loopback tests for `ADSPListener` and
// `ADSPConnection` over `AppleTalkNode` + `QueuedFrameDevice`.

import Foundation
import Testing
import TestSupport
@testable import AppleTalkCore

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
        let lan = VirtualEthernet()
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
        let lan = VirtualEthernet()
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
                // Match both network and node — startup networks in 0xFF00...0xFFFE are chosen
                // independently, so two distinct nodes can share the same 8-bit node byte (1/253).
                source.network != blockedBase.network || source.node != blockedBase.node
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
        let lan = VirtualEthernet()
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
        let lan = VirtualEthernet()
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
        let lan = VirtualEthernet()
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

    @Test func rawDatagramIOSocketFilteringIgnoresOtherSockets() async throws {
        // Minimal shared-wire AppleTalkDatagramIO (delivers datagrams for ALL destination sockets,
        // matching LocalAppleTalkService) to verify ADSPListener & ADSPConnection filter on localSocket.
        actor SharedRawDatagramIO: AppleTalkDatagramIO {
            let localNet: UInt16
            let localNode: UInt8
            var peer: SharedRawDatagramIO?
            private var queue: [AppleTalkDatagram] = []
            private var waiters: [CheckedContinuation<AppleTalkDatagram?, any Error>] = []
            private var closed = false

            init(network: UInt16, node: UInt8) {
                self.localNet = network
                self.localNode = node
            }

            func setPeer(_ peer: SharedRawDatagramIO) { self.peer = peer }
            func open(interface: String, promiscuous: Bool) async throws {}
            func setLocalAddress(network: UInt16, node: UInt8) async throws {}

            func close() async {
                closed = true
                let w = waiters
                waiters.removeAll()
                for c in w { c.resume(throwing: AppleTalkIOError.deviceClosed) }
            }

            func inject(_ datagram: AppleTalkDatagram) {
                guard !closed else { return }
                if !waiters.isEmpty {
                    waiters.removeFirst().resume(returning: datagram)
                } else {
                    queue.append(datagram)
                }
            }

            func sendDDP(
                destination: AppleTalkAddress,
                sourceSocket: UInt8,
                protocolType: UInt8,
                payload: Data
            ) async throws {
                let dg = AppleTalkDatagram(
                    sourceNet: localNet, sourceNode: localNode, sourceSocket: sourceSocket,
                    destinationNet: destination.network, destinationNode: destination.node,
                    destinationSocket: destination.socket,
                    protocolType: protocolType,
                    payload: payload
                )
                await peer?.inject(dg)
            }

            func sendDDPBatch(
                destination: AppleTalkAddress,
                sourceSocket: UInt8,
                protocolType: UInt8,
                payloads: [Data]
            ) async throws {
                for p in payloads {
                    try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: p)
                }
            }

            func readDDP() async throws -> AppleTalkDatagram? {
                if !queue.isEmpty { return queue.removeFirst() }
                if closed { throw AppleTalkIOError.deviceClosed }
                return try await withCheckedThrowingContinuation { continuation in
                    if !queue.isEmpty {
                        continuation.resume(returning: queue.removeFirst())
                    } else if closed {
                        continuation.resume(throwing: AppleTalkIOError.deviceClosed)
                    } else {
                        waiters.append(continuation)
                    }
                }
            }
        }

        let serverIO = SharedRawDatagramIO(network: 100, node: 1)
        let clientIO = SharedRawDatagramIO(network: 100, node: 2)
        await serverIO.setPeer(clientIO)
        await clientIO.setPeer(serverIO)

        let config = fastADSPConfig()
        let listener = await ADSPListener.listen(on: serverIO, localSocket: 200, configuration: config)

        // Inject an OpenReq addressed to a DIFFERENT destination socket (99 != 200): listener must ignore it!
        let strayOpen = try ADSPWire.encode(ADSPPacket.open(
            code: .openRequest,
            sourceConnID: 777,
            firstByteSeq: 0,
            nextRecvSeq: 0,
            recvWindow: 4096,
            parameters: ADSPOpenParameters(version: 0x0100, destinationConnID: 0, attnRecvSeq: 0)
        ))
        await serverIO.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 99, sourceSocket: 150,
            destinationNet: 100, destinationNode: 1, destinationSocket: 99,
            protocolType: ADSPConstants.ddpType,
            payload: strayOpen
        ))
        try await Task.sleep(for: .milliseconds(30))
        #expect(await listener.activeConnectionCount == 0)

        // Real connection targeting socket 200 succeeds cleanly.
        let serverAddr = AppleTalkAddress(network: 100, node: 1, socket: 200)
        async let acceptedTask = listener.accept()
        let clientConn = try await ADSPConnection.connect(
            to: serverAddr,
            over: clientIO,
            localSocket: 201,
            configuration: config
        )
        let serverConn = try await acceptedTask

        // Inject a bogus CloseAdvice addressed to socket 202 (not client's socket 201):
        // clientConn must ignore it and stay open!
        let strayClose = try ADSPWire.encode(ADSPPacket.control(
            .closeAdvice,
            sourceConnID: serverConn.localConnID,
            firstByteSeq: 0,
            nextRecvSeq: 0,
            recvWindow: 4096
        ))
        await clientIO.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 1, sourceSocket: 200,
            destinationNet: 100, destinationNode: 2, destinationSocket: 202,
            protocolType: ADSPConstants.ddpType,
            payload: strayClose
        ))
        try await Task.sleep(for: .milliseconds(30))
        #expect(await clientConn.state == .open)

        try await clientConn.send(Data("still-alive".utf8), eom: true)
        let got = try #require(try await serverConn.receive())
        #expect(got == ADSPReceivedData(data: Data("still-alive".utf8), eom: true))

        await clientConn.close()
        await serverConn.close()
        await listener.close()
        await clientIO.close()
        await serverIO.close()
    }

    @Test func demandDrivenBackpressureBoundedAttentionAndSendSpaceWaiters() async throws {
        let lan = VirtualEthernet()
        let serverNode = lan.node(1)
        let clientNode = lan.node(2)
        defer { serverNode.close(); clientNode.close() }

        let serverBase = try await serverNode.start()
        _ = try await clientNode.start()

        var config = fastADSPConfig(receiveBufferSize: 600)
        config.maxSendBufferSize = 572
        config.maxBufferedAttentions = 1

        let listener = try await ADSPListener.listen(on: serverNode, socket: 245, configuration: config)
        let serverAddr = AppleTalkAddress(network: serverBase.network, node: serverBase.node, socket: 245)

        async let acceptedTask = listener.accept()
        let client = try await ADSPConnection.connect(to: serverAddr, using: clientNode, configuration: config)
        let server = try await acceptedTask

        // Create demand-driven streams WITHOUT iterating them yet: must NOT eagerly drain buffers!
        let dataStream = server.incomingData
        let attnStream = server.attentionMessages

        // Bounded Attention backpressure (maxBufferedAttentions == 1):
        // Attention #1 succeeds immediately; Attention #2 blocks waiting for retry until #1 is consumed.
        try await client.sendAttention(code: 0x0001, data: Data("a1".utf8))
        let secondAttnTask = Task {
            try await client.sendAttention(code: 0x0002, data: Data("a2".utf8))
        }
        try await Task.sleep(for: .milliseconds(120))

        // Consume both attentions via demand-driven `attnStream` -> unblocks Attention #2!
        var collectedAttns: [ADSPAttentionMessage] = []
        for await msg in attnStream {
            collectedAttns.append(msg)
            if collectedAttns.count == 2 { break }
        }
        try await secondAttnTask.value
        #expect(collectedAttns.map(\.code) == [0x0001, 0x0002])

        // Partial send-space backpressure (400 bytes queued out of 572, then 300-byte write waits
        // without spinning while window is closed by unread demand-driven `dataStream`).
        let sendTask = Task {
            try await client.send(Data(repeating: 0x41, count: 400))
            try await client.send(Data(repeating: 0x42, count: 300))
            try await client.send(Data(repeating: 0x43, count: 300), eom: true)
        }
        try await Task.sleep(for: .milliseconds(100))

        var received = Data()
        var sawEOM = false
        for try await chunk in dataStream {
            received.append(chunk.data)
            if chunk.eom {
                sawEOM = true
                break
            }
        }
        try await sendTask.value
        #expect(sawEOM)
        #expect(received.count == 1000)

        await client.close()
        await server.close()
        await listener.close()
    }

    @Test func forwardResetFailsPendingFlushAndInFlightAttentionCancelsCleanly() async throws {
        let lan = VirtualEthernet()
        let serverNode = lan.node(1)
        let clientNode = lan.node(2)
        defer { serverNode.close(); clientNode.close() }

        let serverBase = try await serverNode.start()
        _ = try await clientNode.start()

        let config = fastADSPConfig()
        let listener = try await ADSPListener.listen(on: serverNode, socket: 246, configuration: config)
        let serverAddr = AppleTalkAddress(network: serverBase.network, node: serverBase.node, socket: 246)

        async let acceptedTask = listener.accept()
        let client = try await ADSPConnection.connect(to: serverAddr, using: clientNode, configuration: config)
        let server = try await acceptedTask

        // Blackhole traffic so outbound send stays unacknowledged and in-flight attention stays pending.
        lan.setDropPredicate { _ in true }

        // 1. In-flight sendAttention cancellation resumes immediately with CancellationError.
        let attnTask = Task {
            try await client.sendAttention(code: 0x0099, data: Data("cancel-me".utf8))
        }
        try await Task.sleep(for: .milliseconds(40))
        attnTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await attnTask.value
        }

        // 2. Pending flush() fails immediately with ADSPError.forwardReset when forwardReset() runs.
        try await client.send(Data("will-be-discarded".utf8))
        let flushTask = Task {
            try await client.flush()
        }
        try await Task.sleep(for: .milliseconds(40))

        // Restore network so ForwardResetAck (0x87) completes forwardReset().
        lan.setDropPredicate(nil)
        try await client.forwardReset()
        await #expect(throws: ADSPError.forwardReset) {
            try await flushTask.value
        }

        await client.close()
        await server.close()
        await listener.close()
    }

    @Test("One computer cannot take all connections, nor keep one without saying anything")
    func connectionsOfOneNode() async throws {
        let lan = VirtualEthernet()
        let serverNode = lan.node(1), greedy = lan.node(2), other = lan.node(3)
        defer { serverNode.close(); greedy.close(); other.close() }
        let base = try await serverNode.start()
        _ = try await greedy.start()
        _ = try await other.start()
        let config = fastADSPConfig()
        let listener = try await ADSPListener.listen(
            on: serverNode, socket: 247, configuration: config, maxConnections: 8, maxConnectionsPerNode: 2
        )
        let address = AppleTalkAddress(network: base.network, node: base.node, socket: 247)
        let silent = try await ADSPConnection.connect(to: address, using: greedy, configuration: config)
        let accepted = try await listener.accept()
        let second = try await ADSPConnection.connect(to: address, using: greedy, configuration: config)
        await #expect(throws: ADSPError.connectionDenied) {
            _ = try await ADSPConnection.connect(to: address, using: greedy, configuration: config)
        }
        let third = try await ADSPConnection.connect(to: address, using: other, configuration: config)

        let message = try? await accepted.closing(after: .milliseconds(100), unless: { try await accepted.receive() })
        #expect(message == nil)
        #expect(await accepted.state == .closed)
        for connection in [silent, second, third] { await connection.close() }
        await listener.close()
    }

    @Test func listenerPendingAcceptBacklogDeniesExcessAndConnectionsStreamIsDemandDriven() async throws {
        let lan = VirtualEthernet()
        let serverNode = lan.node(1)
        let clientNode = lan.node(2)
        defer { serverNode.close(); clientNode.close() }

        let serverBase = try await serverNode.start()
        _ = try await clientNode.start()

        let config = fastADSPConfig()
        let listener = try await ADSPListener.listen(
            on: serverNode,
            socket: 247,
            configuration: config,
            maxConnections: 8,
            maxPendingAccepts: 2
        )
        let serverAddr = AppleTalkAddress(network: serverBase.network, node: serverBase.node, socket: 247)

        // Create demand-driven `connections` stream WITHOUT pulling yet: must NOT drain pending backlog!
        let connStream = listener.connections

        let c1 = try await ADSPConnection.connect(to: serverAddr, using: clientNode, configuration: config)
        let c2 = try await ADSPConnection.connect(to: serverAddr, using: clientNode, configuration: config)
        let pendingDeadline = ContinuousClock.now + .seconds(3)
        while await listener.pendingAcceptCount < 2 && ContinuousClock.now < pendingDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await listener.pendingAcceptCount == 2)

        // 3rd client hits maxPendingAccepts == 2 and is denied with OpenDenial!
        // Use a non-retrying open config for this probe so an in-flight retransmitted OpenReq
        // cannot arrive after `connStream` frees a backlog slot and steal the slot from `c3`.
        var singleShotOpenConfig = config
        singleShotOpenConfig.openRetryInterval = .seconds(5)
        singleShotOpenConfig.maxOpenRetries = 0
        await #expect(throws: ADSPError.connectionDenied) {
            _ = try await ADSPConnection.connect(to: serverAddr, using: clientNode, configuration: singleShotOpenConfig)
        }

        // Pulling 1 connection via demand-driven `connStream` frees a backlog slot.
        var accepted: ADSPConnection?
        for await s in connStream {
            accepted = s
            break
        }
        #expect(accepted != nil)
        #expect(await listener.pendingAcceptCount == 1)

        // Now a new client connects cleanly!
        let c3 = try await ADSPConnection.connect(to: serverAddr, using: clientNode, configuration: config)
        #expect(await c3.state == .open)

        await c1.close()
        await c2.close()
        await c3.close()
        await accepted?.close()
        await listener.close()
    }
}
