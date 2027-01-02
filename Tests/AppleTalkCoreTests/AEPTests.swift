// AEPTests.swift
// AppleTalkCoreTests
//
// Comprehensive tests for AppleTalk Echo Protocol (AEP, Inside AppleTalk Ch. 6):
// - Packet encoding, decoding, and boundary validation (0..585 echo data bytes)
// - Always-on AEPResponder logic and loop prevention
// - Target parsing (numeric addresses and NBP names)
// - Reply matching, sequence correlation, timeout, packet loss, and RTT statistics
// - End-to-end ping across EtherTalk (LocalAppleTalkService & AppleTalkNode), LToUDP, and AURP

import Foundation
import Testing
import TestSupport
@testable import AppleTalkCore

// MARK: - Controllable Mock IO for Deterministic Client Tests

private actor ScriptedAEPIO: AppleTalkDatagramIO {
    struct SentRecord: Sendable {
        let destination: AppleTalkAddress
        let sourceSocket: UInt8
        let protocolType: UInt8
        let payload: Data
    }

    private var sent: [SentRecord] = []
    private var incoming: [AppleTalkDatagram] = []
    private var waiter: CheckedContinuation<AppleTalkDatagram?, Never>?
    private var closed = false
    private let responder: @Sendable (SentRecord) -> [AppleTalkDatagram]

    init(responder: @escaping @Sendable (SentRecord) -> [AppleTalkDatagram]) {
        self.responder = responder
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {
        closed = true
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
    }
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        let record = SentRecord(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        )
        sent.append(record)
        let responses = responder(record)
        guard !responses.isEmpty else { return }
        if let w = waiter {
            waiter = nil
            incoming.append(contentsOf: responses.dropFirst())
            w.resume(returning: responses[0])
        } else {
            incoming.append(contentsOf: responses)
        }
    }

    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for payload in payloads {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload)
        }
    }

    private func cancelWaiter() {
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        if !incoming.isEmpty {
            return incoming.removeFirst()
        }
        if closed || Task.isCancelled { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !incoming.isEmpty {
                    continuation.resume(returning: incoming.removeFirst())
                } else if closed || Task.isCancelled {
                    continuation.resume(returning: nil)
                } else {
                    waiter = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter() }
        }
    }

    func sentRecords() -> [SentRecord] { sent }
}

// MARK: - AEP Wire & Responder Unit Tests

@Suite("AppleTalk Echo Protocol (AEP)", .timeLimit(.minutes(1)))
struct AEPTests {

    // MARK: - Wire Codec & Spec Boundaries

    @Test("Wire constants match Inside AppleTalk Ch. 6 & Appendix C")
    func wireConstants() {
        #expect(AEPConstants.protocolType == 4)
        #expect(AEPConstants.echoerSocket == 4)
        #expect(AEPConstants.echoRequest == 1)
        #expect(AEPConstants.echoReply == 2)
        #expect(AEPConstants.minimumPacketSize == 1)
        #expect(AEPConstants.maxPacketSize == 586)
        #expect(AEPConstants.maxDataSize == 585)
    }

    @Test("Encode and decode Echo Request and Echo Reply across 0, 1, 32, and 585 data bytes")
    func encodeDecodeBoundaries() {
        for size in [0, 1, 32, AEPConstants.maxDataSize] {
            let payload = Data((0..<size).map { UInt8($0 & 0xFF) })

            let req = AEPPacket.request(echoData: payload)
            let reqBytes = req.encode()
            #expect(reqBytes.count == 1 + size)
            #expect(reqBytes.first == 0x01)
            #expect(AEPPacket.decode(reqBytes) == req)

            let rep = AEPPacket.reply(echoData: payload)
            let repBytes = rep.encode()
            #expect(repBytes.count == 1 + size)
            #expect(repBytes.first == 0x02)
            #expect(AEPPacket.decode(repBytes) == rep)

            let transformed = AEPPacketBuilder.buildReplyFromRequest(reqBytes)
            #expect(transformed == repBytes)
        }
    }

    @Test("Reject empty, oversized (>586B), and unknown function payloads")
    func rejectInvalidPayloads() {
        // Empty payload
        #expect(AEPPacket.decode(Data()) == nil)
        #expect(AEPPacketBuilder.buildReplyFromRequest(Data()) == nil)

        // Exceeds DDP 586-byte maximum (1 byte function + 586 bytes data = 587 bytes)
        var oversized = Data([AEPConstants.echoRequest])
        oversized.append(Data(repeating: 0xAA, count: AEPConstants.maxDataSize + 1))
        #expect(oversized.count == 587)
        #expect(AEPPacket.decode(oversized) == nil)
        #expect(AEPPacketBuilder.buildReplyFromRequest(oversized) == nil)

        let oversizedDatagram = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 10, sourceSocket: 200,
            destinationNet: 100, destinationNode: 20, destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: oversized
        )
        #expect(AEPPacketBuilder.validateEchoRequest(oversizedDatagram) == .invalid)

        // Unknown function codes
        for code: UInt8 in [0x00, 0x03, 0x7F, 0xFF] {
            let pkt = Data([code, 0x11, 0x22])
            #expect(AEPPacket.decode(pkt) == nil)
            #expect(AEPPacketBuilder.buildReplyFromRequest(pkt) == nil)
        }

        // Echo Reply must NOT be turned into another reply (loop prevention)
        let reply = Data([AEPConstants.echoReply, 0xDE, 0xAD])
        #expect(AEPPacketBuilder.buildReplyFromRequest(reply) == nil)
    }

    @Test("Slice-safe parsing and reply transformation")
    func sliceSafeTransform() {
        let outer = Data([0xFF, 0xFF, AEPConstants.echoRequest, 0x12, 0x34, 0x56])
        let slice = outer.dropFirst(2) // startIndex == 2
        let reply = AEPPacketBuilder.buildReplyFromRequest(slice)
        #expect(reply == Data([AEPConstants.echoReply, 0x12, 0x34, 0x56]))
        #expect(AEPPacketBuilder.parse(slice) == .request(echoData: Data([0x12, 0x34, 0x56])))
    }

    @Test("Ping payload builder respects size bounds and sequence uniqueness")
    func pingPayloadBuilder() {
        #expect(AEPPacketBuilder.buildPingPayload(sessionToken: 0x11223344, sequence: 1, size: 0).isEmpty)
        #expect(AEPPacketBuilder.buildPingPayload(sessionToken: 0x11223344, sequence: 1, size: 1) == Data([0x01]))
        #expect(AEPPacketBuilder.buildPingPayload(sessionToken: 0x11223344, sequence: 0x0102, size: 2) == Data([0x01, 0x02]))
        #expect(AEPPacketBuilder.buildPingPayload(sessionToken: 0x11223344, sequence: 5, size: 4).count == 4)

        let p1 = AEPPacketBuilder.buildPingPayload(sessionToken: 0xAABBCCDD, sequence: 1, size: 32)
        let p2 = AEPPacketBuilder.buildPingPayload(sessionToken: 0xAABBCCDD, sequence: 2, size: 32)
        #expect(p1.count == 32)
        #expect(p2.count == 32)
        #expect(p1 != p2)

        // Clamps above maxDataSize
        #expect(AEPPacketBuilder.buildPingPayload(sessionToken: 1, sequence: 1, size: 999).count == AEPConstants.maxDataSize)
    }

    // MARK: - AEPResponder Pure Logic

    @Test("AEPResponder transforms Echo Request on socket 4 to Echo Reply")
    func responderTransformsValidRequest() throws {
        let local = AppleTalkAddress(network: 100, node: 42, socket: 0)
        let srcMAC: [UInt8] = [0x02, 0x11, 0x22, 0x33, 0x44, 0x55]
        let req = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 99, sourceSocket: 240,
            destinationNet: 100, destinationNode: 42, destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([0x01, 0xCA, 0xFE, 0xBA, 0xBE]),
            linkSource: srcMAC
        )

        let reply = try #require(AEPResponder.makeReply(for: req, localAddress: local))
        #expect(reply.destination == AppleTalkAddress(network: 100, node: 99, socket: 240))
        #expect(reply.sourceSocket == 4)
        #expect(reply.protocolType == 4)
        #expect(reply.payload == Data([0x02, 0xCA, 0xFE, 0xBA, 0xBE]))
        #expect(reply.replyHardwareAddress == srcMAC)
    }

    @Test("AEPResponder enforces socket 4, protocol 4, address matching, and loop prevention")
    func responderFiltersInvalidDatagrams() {
        let local = AppleTalkAddress(network: 100, node: 42, socket: 0)
        let validPayload = Data([0x01, 0xAA, 0xBB])

        func dg(
            srcNet: UInt16 = 100, srcNode: UInt8 = 99, srcSock: UInt8 = 200,
            dstNet: UInt16 = 100, dstNode: UInt8 = 42, dstSock: UInt8 = 4,
            proto: UInt8 = 4, payload: Data = validPayload
        ) -> AppleTalkDatagram {
            AppleTalkDatagram(
                sourceNet: srcNet, sourceNode: srcNode, sourceSocket: srcSock,
                destinationNet: dstNet, destinationNode: dstNode, destinationSocket: dstSock,
                protocolType: proto, payload: payload
            )
        }

        // Nil local address (passive sniffer) never replies
        #expect(AEPResponder.makeReply(for: dg(), localAddress: nil) == nil)
        // Wrong socket / protocol / function
        #expect(AEPResponder.makeReply(for: dg(dstSock: 200), localAddress: local) == nil)
        #expect(AEPResponder.makeReply(for: dg(proto: 3), localAddress: local) == nil)
        #expect(AEPResponder.makeReply(for: dg(payload: Data([0x02, 0xAA])), localAddress: local) == nil)
        #expect(AEPResponder.makeReply(for: dg(payload: Data()), localAddress: local) == nil)
        // Invalid source node or socket
        #expect(AEPResponder.makeReply(for: dg(srcNode: 0), localAddress: local) == nil)
        #expect(AEPResponder.makeReply(for: dg(srcNode: 0xFF), localAddress: local) == nil)
        #expect(AEPResponder.makeReply(for: dg(srcSock: 0), localAddress: local) == nil)
        #expect(AEPResponder.makeReply(for: dg(srcSock: 0xFF), localAddress: local) == nil)
        // Addressed to another node or another network
        #expect(AEPResponder.makeReply(for: dg(dstNode: 43), localAddress: local) == nil)
        #expect(AEPResponder.makeReply(for: dg(dstNet: 200), localAddress: local) == nil)
        // Self-echo from wire rejected
        #expect(AEPResponder.makeReply(for: dg(srcNet: 100, srcNode: 42), localAddress: local) == nil)
        // Intranode self-ping allowed from non-4 socket, rejected from socket 4
        #expect(AEPResponder.makeReply(for: dg(srcNet: 100, srcNode: 42, srcSock: 200), localAddress: local, allowIntranodeSelf: true) != nil)
        #expect(AEPResponder.makeReply(for: dg(srcNet: 100, srcNode: 42, srcSock: 4), localAddress: local, allowIntranodeSelf: true) == nil)
        // Remote node sharing our node ID on a different network IS valid
        #expect(AEPResponder.makeReply(for: dg(srcNet: 200, srcNode: 42), localAddress: local) != nil)
        // Broadcast destination on local cable or networkRange IS accepted
        #expect(AEPResponder.makeReply(for: dg(dstNet: 0, dstNode: 0xFF), localAddress: local) != nil)
        let range = AppleTalkNetworkRange(start: 100, end: 105)
        #expect(AEPResponder.makeReply(for: dg(dstNet: 103, dstNode: 0xFF), localAddress: local, networkRange: range) != nil)
    }

    // MARK: - Target Parsing (Numeric & NBP)

    @Test("Parse numeric AppleTalk addresses and normalize socket to 4")
    func parseNumericTargets() {
        #expect(AEPPingTarget.parse("65280.226") == .address(AppleTalkAddress(network: 65280, node: 226, socket: 4)))
        #expect(AEPPingTarget.parse("65280.226.250") == .address(AppleTalkAddress(network: 65280, node: 226, socket: 4)))
        #expect(AEPPingTarget.parse("65280:226:250") == .address(AppleTalkAddress(network: 65280, node: 226, socket: 4)))
        #expect(AEPPingTarget.parse("0.42") == .address(AppleTalkAddress(network: 0, node: 42, socket: 4)))
        #expect(AEPPingTarget.parse("  100.5  ") == .address(AppleTalkAddress(network: 100, node: 5, socket: 4)))
    }

    @Test("Parse NBP names with object, optional type, and optional zone")
    func parseNBPTargets() {
        #expect(AEPPingTarget.parse("Mac7") == .nbpName(object: "Mac7", type: "=", zone: "*"))
        #expect(AEPPingTarget.parse("Mac7:AFPServer@*") == .nbpName(object: "Mac7", type: "AFPServer", zone: "*"))
        #expect(AEPPingTarget.parse("Mac7:AFPServer@Engineering") == .nbpName(object: "Mac7", type: "AFPServer", zone: "Engineering"))
        #expect(AEPPingTarget.parse("Mac7:LaserWriter") == .nbpName(object: "Mac7", type: "LaserWriter", zone: "*"))
        #expect(AEPPingTarget.parse("Mac7:AFPServer:Engineering") == .nbpName(object: "Mac7", type: "AFPServer", zone: "Engineering"))
        #expect(AEPPingTarget.parse("Mac7@Engineering") == .nbpName(object: "Mac7", type: "=", zone: "Engineering"))
        #expect(AEPPingTarget.parse("Mac7: @*") == .nbpName(object: "Mac7", type: "=", zone: "*"))
        #expect(AEPPingTarget.parse("Mac7 : AFPServer @ *") == .nbpName(object: "Mac7", type: "AFPServer", zone: "*"))
        #expect(AEPPingTarget.parse(":AFPServer@*") == .nbpName(object: "=", type: "AFPServer", zone: "*"))
    }

    @Test("Reject empty and out-of-range numeric targets")
    func rejectInvalidTargets() {
        #expect(AEPPingTarget.parse("") == nil)
        #expect(AEPPingTarget.parse("   ") == nil)
        #expect(AEPPingTarget.parse("99999.1") == nil)
        #expect(AEPPingTarget.parse("100.300") == nil)
        #expect(AEPPingTarget.parse("100.0") == nil)
        #expect(AEPPingTarget.parse("100.42.999") == nil)
        #expect(AEPPingTarget.parse("100:0:4") == nil)
    }

    // MARK: - Reply Matching & Statistics

    @Test("Reply matching validates protocol, sockets, responder address, and exact payload")
    func replyMatching() {
        let target = AppleTalkAddress(network: 100, node: 226, socket: 4)
        let expected = Data([0x10, 0x20, 0x30, 0x40])

        let valid = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 226, sourceSocket: 4,
            destinationNet: 100, destinationNode: 42, destinationSocket: 240,
            protocolType: 4,
            payload: AEPPacketBuilder.echoReplyPacket(echoData: expected)
        )
        #expect(AEPPingClient.matchesReply(valid, expectedTarget: target, expectedSourceSocket: 240, expectedEchoData: expected))

        // Wrong source socket (not 4)
        let wrongSrcSock = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 226, sourceSocket: 250,
            destinationNet: 100, destinationNode: 42, destinationSocket: 240,
            protocolType: 4,
            payload: AEPPacketBuilder.echoReplyPacket(echoData: expected)
        )
        #expect(!AEPPingClient.matchesReply(wrongSrcSock, expectedTarget: target, expectedSourceSocket: 240, expectedEchoData: expected))

        // Wrong destination socket
        #expect(!AEPPingClient.matchesReply(valid, expectedTarget: target, expectedSourceSocket: 241, expectedEchoData: expected))

        // Wrong responder node
        let wrongNode = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 227, sourceSocket: 4,
            destinationNet: 100, destinationNode: 42, destinationSocket: 240,
            protocolType: 4,
            payload: AEPPacketBuilder.echoReplyPacket(echoData: expected)
        )
        #expect(!AEPPingClient.matchesReply(wrongNode, expectedTarget: target, expectedSourceSocket: 240, expectedEchoData: expected))

        // Corrupted payload byte
        let corrupted = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 226, sourceSocket: 4,
            destinationNet: 100, destinationNode: 42, destinationSocket: 240,
            protocolType: 4,
            payload: AEPPacketBuilder.echoReplyPacket(echoData: Data([0x10, 0x20, 0x30, 0x41]))
        )
        #expect(!AEPPingClient.matchesReply(corrupted, expectedTarget: target, expectedSourceSocket: 240, expectedEchoData: expected))

        // Echo Request instead of Echo Reply
        let reqNotReply = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 226, sourceSocket: 4,
            destinationNet: 100, destinationNode: 42, destinationSocket: 240,
            protocolType: 4,
            payload: AEPPacketBuilder.echoRequestPacket(echoData: expected)
        )
        #expect(!AEPPingClient.matchesReply(reqNotReply, expectedTarget: target, expectedSourceSocket: 240, expectedEchoData: expected))

        // Network 0 wildcard matches (Inside AppleTalk Ch. 4 p. 4-21)
        let netZeroTarget = AppleTalkAddress(network: 0, node: 226, socket: 4)
        #expect(AEPPingClient.matchesReply(valid, expectedTarget: netZeroTarget, expectedSourceSocket: 240, expectedEchoData: expected))
    }

    @Test("A tally counts replies without keeping them")
    func pingTally() {
        let target = AppleTalkAddress(network: 100, node: 226, socket: 4)
        var tally = AEPPingTally(target: target)
        for sequence in UInt16(1)...10_000 {
            tally.add(AEPPingReply(
                sequence: sequence, target: target, responder: target, payloadSize: 32,
                roundTripTime: sequence % 4 == 0 ? nil : .milliseconds(Int(sequence % 4) * 10)))
        }
        let statistics = tally.statistics
        #expect(statistics.transmitted == 10_000)
        #expect(statistics.received == 7_500)
        #expect(statistics.minRTT == .milliseconds(10))
        #expect(statistics.avgRTT == .milliseconds(20))
        #expect(statistics.maxRTT == .milliseconds(30))
    }

    @Test("Ping statistics compute loss percentage and min/avg/max RTT accurately")
    func pingStatisticsCalculation() throws {
        let target = AppleTalkAddress(network: 100, node: 226, socket: 4)
        let replies: [AEPPingReply] = [
            AEPPingReply(sequence: 1, target: target, responder: target, payloadSize: 32, roundTripTime: .milliseconds(10)),
            AEPPingReply(sequence: 2, target: target, responder: nil, payloadSize: 32, roundTripTime: nil),
            AEPPingReply(sequence: 3, target: target, responder: target, payloadSize: 32, roundTripTime: .milliseconds(20)),
            AEPPingReply(sequence: 4, target: target, responder: target, payloadSize: 32, roundTripTime: .milliseconds(30)),
        ]
        let stats = AEPPingStatistics(target: target, replies: replies)
        #expect(stats.transmitted == 4)
        #expect(stats.received == 3)
        #expect(stats.lost == 1)
        #expect(abs(stats.packetLossPercent - 25.0) < 0.001)
        #expect(abs(try #require(stats.minRTTMilliseconds) - 10.0) < 0.01)
        #expect(abs(try #require(stats.avgRTTMilliseconds) - 20.0) < 0.01)
        #expect(abs(try #require(stats.maxRTTMilliseconds) - 30.0) < 0.01)

        // 100% packet loss
        let allLost = AEPPingStatistics(target: target, replies: [
            AEPPingReply(sequence: 1, target: target, responder: nil, payloadSize: 32, roundTripTime: nil),
            AEPPingReply(sequence: 2, target: target, responder: nil, payloadSize: 32, roundTripTime: nil),
        ])
        #expect(allLost.transmitted == 2)
        #expect(allLost.received == 0)
        #expect(allLost.lost == 2)
        #expect(abs(allLost.packetLossPercent - 100.0) < 0.001)
        #expect(allLost.minRTT == nil)
        #expect(allLost.avgRTT == nil)
        #expect(allLost.maxRTT == nil)

        // Empty run
        let empty = AEPPingStatistics(target: target, replies: [])
        #expect(empty.transmitted == 0)
        #expect(empty.received == 0)
        #expect(empty.packetLossPercent == 0.0)
    }

    // MARK: - Deterministic Client Sequence Matching, Loss & Timeout

    @Test("Ping client handles timeouts, corrupted/stale replies, and sequence matching")
    func clientHandlesTimeoutsAndStaleReplies() async throws {
        let target = AppleTalkAddress(network: 100, node: 55, socket: 4)
        let counter = NSLock()
        nonisolated(unsafe) var callIndex = 0
        nonisolated(unsafe) var firstRequestPayload = Data()

        let mockIO = ScriptedAEPIO { sent in
            let index: Int = counter.withLock {
                callIndex += 1
                if callIndex == 1 { firstRequestPayload = sent.payload }
                return callIndex
            }
            switch index {
            case 1:
                // Valid reply for seq 1
                let replyPayload = AEPPacketBuilder.buildReplyFromRequest(sent.payload)!
                return [AppleTalkDatagram(
                    sourceNet: 100, sourceNode: 55, sourceSocket: 4,
                    destinationNet: 100, destinationNode: 1, destinationSocket: sent.sourceSocket,
                    protocolType: 4, payload: replyPayload
                )]
            case 2:
                // Drop seq 2 completely -> timeout
                return []
            case 3:
                // First deliver a stale reply from seq 1, then a corrupted reply, then the valid seq 3 reply
                let staleReply = AEPPacketBuilder.buildReplyFromRequest(firstRequestPayload)!
                var corruptedReply = AEPPacketBuilder.buildReplyFromRequest(sent.payload)!
                corruptedReply[corruptedReply.count - 1] ^= 0xFF
                let validReply = AEPPacketBuilder.buildReplyFromRequest(sent.payload)!
                return [
                    AppleTalkDatagram(
                        sourceNet: 100, sourceNode: 55, sourceSocket: 4,
                        destinationNet: 100, destinationNode: 1, destinationSocket: sent.sourceSocket,
                        protocolType: 4, payload: staleReply
                    ),
                    AppleTalkDatagram(
                        sourceNet: 100, sourceNode: 55, sourceSocket: 4,
                        destinationNet: 100, destinationNode: 1, destinationSocket: sent.sourceSocket,
                        protocolType: 4, payload: corruptedReply
                    ),
                    AppleTalkDatagram(
                        sourceNet: 100, sourceNode: 55, sourceSocket: 4,
                        destinationNet: 100, destinationNode: 1, destinationSocket: sent.sourceSocket,
                        protocolType: 4, payload: validReply
                    ),
                ]
            default:
                return []
            }
        }

        let client = AEPPingClient(io: mockIO)
        let result = try await client.ping(
            target: target,
            configuration: AEPPingConfiguration(
                count: 3,
                interval: .milliseconds(10),
                timeout: .seconds(2),
                payloadSize: 24,
                sourceSocket: 240
            )
        )

        try #require(result.replies.count == 3)
        #expect(result.replies[0].sequence == 1)
        #expect(result.replies[0].succeeded)
        #expect(result.replies[0].payloadSize == 24)
        #expect(result.replies[0].responder == target)

        #expect(result.replies[1].sequence == 2)
        #expect(!result.replies[1].succeeded)
        #expect(result.replies[1].responder == nil)
        #expect(result.replies[1].roundTripTime == nil)

        #expect(result.replies[2].sequence == 3)
        #expect(result.replies[2].succeeded)
        #expect(result.replies[2].responder == target)

        #expect(result.statistics.transmitted == 3)
        #expect(result.statistics.received == 2)
        #expect(result.statistics.lost == 1)
    }

    @Test("Ping client rejects payload size outside 0...585")
    func clientRejectsInvalidPayloadSize() async {
        let mockIO = ScriptedAEPIO { _ in [] }
        let client = AEPPingClient(io: mockIO)
        let target = AppleTalkAddress(network: 100, node: 55, socket: 4)

        await #expect(throws: AEPPingError.invalidPayloadSize(586)) {
            _ = try await client.pingOnce(target: target, payloadSize: 586, timeout: .milliseconds(20))
        }
        await #expect(throws: AEPPingError.invalidPayloadSize(-1)) {
            _ = try await client.ping(target: target, configuration: AEPPingConfiguration(count: 1, payloadSize: -1))
        }
    }

    // MARK: - End-to-End Integration Across All Transports

    @Test("End-to-end EtherTalk LocalAppleTalkService always-on AEP responder + ping client")
    func etherTalkLocalServiceAutoEchoAndPing() async throws {
        let lan = VirtualEthernet()
        let macA: [UInt8] = [0x02, 0xAE, 0x00, 0x00, 0x00, 0x01]
        let macB: [UInt8] = [0x02, 0xAE, 0x00, 0x00, 0x00, 0x02]
        let devA = lan.attach(mac: macA)
        let devB = lan.attach(mac: macB)
        defer { devA.close(); devB.close() }

        let serviceA = LocalAppleTalkService(device: devA, mac: macA)
        let serviceB = LocalAppleTalkService(device: devB, mac: macB)
        try await serviceA.setLocalAddress(network: 0xFF00, node: 10)
        try await serviceB.setLocalAddress(network: 0xFF00, node: 20)

        // Pump B's readDDP() with NO custom AEP code at all — B's built-in AEP responder answers automatically!
        let pumpB = Task {
            while !Task.isCancelled {
                _ = try? await serviceB.readDDP(until: ContinuousClock.now + .milliseconds(30))
            }
        }
        defer { pumpB.cancel() }

        let client = AEPPingClient(io: serviceA)
        let target = AppleTalkAddress(network: 0xFF00, node: 20, socket: 4)

        // Test 0-byte, 32-byte, and max 585-byte echo payloads
        for size in [0, 32, AEPConstants.maxDataSize] {
            let reply = try await client.pingOnce(
                target: target,
                sequence: 1,
                payloadSize: size,
                timeout: .seconds(3),
                sourceSocket: 240
            )
            #expect(reply.succeeded)
            #expect(reply.payloadSize == size)
            #expect(reply.ddpPayloadSize == size + 1)
            #expect(reply.responder == target)
        }
    }

    @Test("Rapid sequential pingOnce calls tear down previous reader deterministically without reply stealing")
    func rapidSequentialPingOnceNoReplyStealing() async throws {
        let lan = VirtualEthernet()
        let macA: [UInt8] = [0x02, 0xAE, 0x00, 0x00, 0x00, 0x11]
        let macB: [UInt8] = [0x02, 0xAE, 0x00, 0x00, 0x00, 0x12]
        let devA = lan.attach(mac: macA)
        let devB = lan.attach(mac: macB)
        defer { devA.close(); devB.close() }

        let serviceA = LocalAppleTalkService(device: devA, mac: macA)
        let serviceB = LocalAppleTalkService(device: devB, mac: macB)
        try await serviceA.setLocalAddress(network: 0xFF00, node: 30)
        try await serviceB.setLocalAddress(network: 0xFF00, node: 40)

        let pumpB = Task {
            while !Task.isCancelled {
                _ = try? await serviceB.readDDP(until: ContinuousClock.now + .milliseconds(30))
            }
        }
        defer { pumpB.cancel() }

        let client = AEPPingClient(io: serviceA)
        let target = AppleTalkAddress(network: 0xFF00, node: 40, socket: 4)

        for seq in UInt16(1)...UInt16(20) {
            let reply = try await client.pingOnce(
                target: target,
                sequence: seq,
                payloadSize: 32,
                timeout: .seconds(2),
                sourceSocket: 241
            )
            #expect(reply.succeeded)
            #expect(reply.responder == target)
        }
    }

    @Test("End-to-end AppleTalkNode NBP resolution + AEP ping + intranode ping")
    func appleTalkNodeNBPResolveAndPing() async throws {
        let lan = VirtualEthernet()
        let clientNode = lan.node(10)
        let serverNode = lan.node(20)
        defer { clientNode.close(); serverNode.close() }

        let serverSocket = try await serverNode.openSocket(250)
        try serverSocket.registerNBPName(object: "Mac7", type: "AFPServer", zone: "*")
        let serverAddr = try #require(serverNode.address)

        let clientSocket = try await clientNode.openSocket()
        let clientAddr = try #require(clientNode.address)

        // Resolve "Mac7" (default wildcard type "=") via NBP and verify socket is normalized to 4
        let parsed = try #require(AEPPingTarget.parse("Mac7"))
        let (resolvedAddr, resolvedName) = try await AEPPingClient.resolveTarget(
            parsed,
            io: clientSocket,
            localAddress: clientAddr,
            replySocket: clientSocket.number,
            timeout: .seconds(2)
        )
        #expect(resolvedAddr == AppleTalkAddress(network: serverAddr.network, node: serverAddr.node, socket: 4))
        #expect(resolvedName == "Mac7:AFPServer@*")

        // Ping serverNode via clientSocket
        let client = AEPPingClient(io: clientSocket)
        let result = try await client.ping(
            target: resolvedAddr,
            configuration: AEPPingConfiguration(
                count: 3,
                interval: .milliseconds(10),
                timeout: .seconds(3),
                payloadSize: 48
            ),
            resolvedNBPName: resolvedName
        )
        #expect(result.statistics.transmitted == 3)
        #expect(result.statistics.received == 3)
        #expect(result.statistics.packetLossPercent == 0.0)
        #expect(result.resolvedNBPName == "Mac7:AFPServer@*")

        // Intranode self-ping (clientNode pings its own Echoer on socket 4)
        let selfTarget = AppleTalkAddress(network: clientAddr.network, node: clientAddr.node, socket: 4)
        let selfReply = try await client.pingOnce(target: selfTarget, sequence: 1, payloadSize: 16, timeout: .seconds(3))
        #expect(selfReply.succeeded)
        #expect(selfReply.responder == selfTarget)
    }

    #if !os(WASI)
    @Test("End-to-end LToUDP always-on AEP responder + ping client")
    func ltoUDPAutoEchoAndPing() async throws {
        let bus = LToUDPPacketBus()
        let responder = LToUDPService(preferredNode: 120, probeCount: 2, probeInterval: .milliseconds(5), bus: bus)
        let initiator = LToUDPService(preferredNode: 10, probeCount: 2, probeInterval: .milliseconds(5), bus: bus)

        try await responder.open(interface: "ltoudp", promiscuous: false)
        try await initiator.open(interface: "ltoudp", promiscuous: false)
        defer {
            Task {
                await responder.close()
                await initiator.close()
            }
        }

        let responderAddr = try #require(await responder.acquiredLocalAddress())
        let target = AppleTalkAddress(network: responderAddr.network, node: responderAddr.node, socket: 4)

        // Responder has NO consumer reading from it — LToUDPService's always-on AEP responder answers directly!
        let client = AEPPingClient(io: initiator)
        let result = try await client.ping(
            target: target,
            configuration: AEPPingConfiguration(
                count: 3,
                interval: .milliseconds(10),
                timeout: .seconds(3),
                payloadSize: 40,
                sourceSocket: 240
            )
        )

        #expect(result.statistics.transmitted == 3)
        #expect(result.statistics.received == 3)
        #expect(result.statistics.packetLossPercent == 0.0)
        #expect(result.replies.allSatisfy { $0.responder?.node == responderAddr.node && $0.responder?.socket == 4 })
    }

    @Test("End-to-end AURP tunnel always-on AEP responder + ping client")
    func aurpTunnelAutoEchoAndPing() async throws {
        let (linkA, linkB) = AURPLoopbackWireLink.makePair(
            diA: .ipv4(10, 0, 1, 1),
            diB: .ipv4(10, 0, 2, 1)
        )

        let peerB = AURPTunnelService(
            peerHost: "10.0.1.1",
            localNetwork: 200,
            localNode: 88,
            exportedRoutes: [AURPRouteTuple(rangeStart: 200, rangeEnd: 200, isExtended: true, distance: 1)],
            exportedZones: [200: ["RemoteZone"]],
            handshakeTimeout: .seconds(5),
            link: linkB
        )
        let peerA = AURPTunnelService(
            peerHost: "10.0.2.1",
            localNetwork: 100,
            localNode: 44,
            exportedRoutes: [AURPRouteTuple(rangeStart: 100, rangeEnd: 100, isExtended: true, distance: 1)],
            exportedZones: [100: ["LocalZone"]],
            handshakeTimeout: .seconds(5),
            link: linkA
        )

        try await peerB.startListenerOnly()
        try await peerA.open(interface: "aurp://10.0.2.1:387", promiscuous: false)
        defer {
            Task {
                await peerA.close()
                await peerB.close()
            }
        }

        // Peer B has NO consumer reading DDP — its built-in AEP responder answers over the AURP tunnel!
        let target = AppleTalkAddress(network: 200, node: 88, socket: 4)
        let client = AEPPingClient(io: peerA)
        let result = try await client.ping(
            target: target,
            configuration: AEPPingConfiguration(
                count: 2,
                interval: .milliseconds(10),
                timeout: .seconds(3),
                payloadSize: 64,
                sourceSocket: 240
            )
        )

        #expect(result.statistics.transmitted == 2)
        #expect(result.statistics.received == 2)
        #expect(result.statistics.packetLossPercent == 0.0)
        #expect(result.replies.allSatisfy { $0.responder == target })
    }
    #endif

    // MARK: - Packet Decoder

    @Test("AppleTalkPacketDecoder flags oversized AEP payload warning cleanly")
    func packetDecoderOversizedAEP() {
        var oversized = Data([AEPConstants.echoRequest])
        oversized.append(Data(repeating: 0x55, count: AEPConstants.maxDataSize + 1))
        let dg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 240,
            destinationNet: 100, destinationNode: 226, destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: oversized
        )
        let decoded = AppleTalkPacketDecoder.decodeDatagram(dg)
        #expect(decoded.protocolKind == .aep)
        #expect(decoded.details.contains { $0.field == "Warning" && $0.value.contains("586") })
    }
}
