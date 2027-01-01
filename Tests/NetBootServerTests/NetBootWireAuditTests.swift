// NetBootWireAuditTests.swift
// Targeted regression tests for NetBootServer wire-edge and reply-routing audit fixes.

import Testing
import Foundation
import AppleTalkCore
import Utilities
@testable import NetBootServer

/// Minimal in-memory `AppleTalkDatagramIO` that hands over the given datagrams.
private actor AuditA2BootIO: AppleTalkDatagramIO {
    private var incoming: [AppleTalkDatagram] = []
    private var waitsForReplies = false
    private var deliveredCount = 0
    private(set) var sentCount = 0

    init(incoming: [AppleTalkDatagram] = []) {
        self.incoming = incoming
    }

    /// Hand over `requests`, each only when the one before it has its reply, as a client does.
    /// A socket drops packets when too many of them wait.
    func ask(_ requests: [AppleTalkDatagram]) {
        waitsForReplies = true
        incoming = requests
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func close() async {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        sentCount += 1
    }
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
        sentCount += payloads.count
    }
    func readDDP() async throws -> AppleTalkDatagram? {
        guard !incoming.isEmpty, !waitsForReplies || sentCount >= deliveredCount else {
            try? await Task.sleep(for: .milliseconds(1))
            return nil
        }
        deliveredCount += 1
        return incoming.removeFirst()
    }
}

@Suite("NetBoot Protocol Wire Audit Regression Tests")
struct NetBootWireAuditTests {

    @Test("NetBoot1IPRange.count does not trap on full 0.0.0.0...255.255.255.255 range")
    func netBoot1FullIPRangeCountNoOverflow() throws {
        let range = try #require(NetBoot1IPRange(start: .zero, end: .broadcast))
        #expect(range.count == UInt32.max)
    }

    @Test("A2BootClient.fetchBlock filters destinationSocket and accepts server.network == 0 replies")
    func a2BootClientFiltersSocketAndAcceptsLocalNetZero() async throws {
        let blockPayload = Data(repeating: 0x5A, count: A2BootConstants.blockSize)
        // ATP TResp (0x80) | EOM (0x10) = 0x90
        let wrongPayload = ATPPacketBuilder.responsePacket(
            transactionID: 0x0042, sequenceNumber: 0, userBytes: 0, payload: Data(repeating: 0xEE, count: A2BootConstants.blockSize)
        )
        let goodPayload = ATPPacketBuilder.responsePacket(
            transactionID: 0x0042, sequenceNumber: 0, userBytes: 0, payload: blockPayload
        )

        let wrongSocketReply = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 5, sourceSocket: 245,
            destinationNet: 100, destinationNode: 9, destinationSocket: 199, // wrong socket!
            protocolType: DDPConstants.protocolATP,
            payload: wrongPayload
        )
        let validReply = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 5, sourceSocket: 245,
            destinationNet: 100, destinationNode: 9, destinationSocket: 130,
            protocolType: DDPConstants.protocolATP,
            payload: goodPayload
        )

        let io = AuditA2BootIO(incoming: [wrongSocketReply, validReply])
        // Query server with `network == 0` (local network / non-extended LocalTalk)
        let result = try await A2BootClient.fetchBlock(
            io: io,
            localSocket: 130,
            server: AppleTalkAddress(network: 0, node: 5, socket: 245),
            kind: .proDOS16BootBlocks,
            blockNumber: 0,
            transactionID: 0x0042,
            exactlyOnce: false,
            // Both replies are already queued, so only a broken filter gets near this limit.
            timeout: .seconds(45)
        )
        #expect(result.data == blockPayload)
    }

    /// Run an A2Boot server over `requests` and return its state after it has answered them all.
    /// The clock advances 10 ms per call, so cache entries have distinct ages and none expires.
    private func serve(
        _ requests: [(client: Int, exactlyOnce: Bool, transactionID: UInt16, block: UInt8)]
    ) async throws -> A2BootServerSnapshot {
        let kind = A2BootFileKind.proDOS16BootBlocks
        let io = AuditA2BootIO()
        let datagrams = requests.map { request in
            AppleTalkDatagram(
                sourceNet: 100, sourceNode: UInt8(10 + request.client / 100), sourceSocket: UInt8(128 + request.client % 100),
                destinationNet: 100, destinationNode: 5, destinationSocket: A2BootConstants.defaultSocket,
                protocolType: DDPConstants.protocolATP,
                payload: ATPPacketBuilder.requestPacket(
                    transactionID: request.transactionID,
                    userBytes: ATPHeader.userBytes(kind.rawValue, request.block, 0, 0),
                    payload: Data(),
                    exactlyOnce: request.exactlyOnce,
                    bitmap: ATPPacketBuilder.bitmapSingle
                )
            )
        }
        final class Ticks: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0.0
            func next() -> Date { lock.withLock { value += 0.01; return Date(timeIntervalSince1970: value) } }
        }
        let ticks = Ticks()
        let server = A2BootServer(
            io: io, interface: "test",
            localAddress: AppleTalkAddress(network: 100, node: 5, socket: A2BootConstants.defaultSocket),
            configuration: A2BootConfiguration(isEnabled: true),
            preloadedStore: A2BootBlockStore(files: [kind: Data(count: A2BootConstants.blockSize)]),
            clock: { ticks.next() }
        )
        _ = try await server.start()
        await io.ask(datagrams)
        while await io.sentCount < requests.count { try await Task.sleep(for: .milliseconds(5)) }
        let snapshot = await server.snapshot()
        await server.stop()
        return snapshot
    }

    @Test("A2BootServer keeps at most 256 exactly-once replies", .timeLimit(.minutes(1)))
    func a2BootReplyCacheLimit() async throws {
        // 300 requests without TRel, then duplicates of the last and of the first one. The first
        // has left the cache, so it counts as a new request.
        let transactions = Array(1...300) + [300, 1]
        let snapshot = try await serve(transactions.map { (client: 0, exactlyOnce: true, transactionID: UInt16($0), block: 0) })
        #expect(snapshot.blocksServed == 301)
    }

    @Test("A2BootServer tracks at most 256 boot stages", .timeLimit(.minutes(1)))
    func a2BootStageLimit() async throws {
        // 257 clients start a stage, then the first and the last one read to the end. The first
        // is no longer tracked, so only the last counts as a completed boot.
        var requests = (0...256).map { (client: $0, exactlyOnce: false, transactionID: UInt16(1), block: UInt8(0)) }
        requests += [0, 256].map { (client: $0, exactlyOnce: false, transactionID: 2, block: 1) }
        let snapshot = try await serve(requests)
        #expect(snapshot.completedBoots == 1)
    }
}
