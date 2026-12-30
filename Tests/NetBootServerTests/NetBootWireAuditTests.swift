// NetBootWireAuditTests.swift
// Targeted regression tests for NetBootServer wire-edge and reply-routing audit fixes.

import Testing
import Foundation
import AppleTalkCore
@testable import NetBootServer

/// Minimal in-memory `AppleTalkDatagramIO` for testing `A2BootClient.fetchBlock` filtering.
private actor AuditA2BootIO: AppleTalkDatagramIO {
    private var incoming: [AppleTalkDatagram] = []
    private(set) var sentCount = 0

    init(incoming: [AppleTalkDatagram]) {
        self.incoming = incoming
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
        guard !incoming.isEmpty else {
            try? await Task.sleep(for: .milliseconds(20))
            return nil
        }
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
        let wrongPayload = A2BootATPHeader(
            controlInfo: 0x90,
            bitmapOrSeq: 0,
            transactionID: 0x0042,
            userBytes: (0, 0, 0, 0),
            data: Data(repeating: 0xEE, count: A2BootConstants.blockSize)
        ).encode()
        let goodPayload = A2BootATPHeader(
            controlInfo: 0x90,
            bitmapOrSeq: 0,
            transactionID: 0x0042,
            userBytes: (0, 0, 0, 0),
            data: blockPayload
        ).encode()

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
}
