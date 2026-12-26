// ADSPStateMachineTests.swift
// AppleTalkCoreTests
//
// Deterministic unit tests for ADSPSequence modular arithmetic and
// ADSPStateMachine covering Inside AppleTalk Chapter 12 transitions.

import Foundation
import Testing
@testable import AppleTalkCore

@Suite("ADSP Sequence & State Machine")
struct ADSPStateMachineTests {
    private let clientAddr = AppleTalkAddress(network: 100, node: 10, socket: 130)
    private let serverAddr = AppleTalkAddress(network: 100, node: 20, socket: 200)
    private let altServerAddr = AppleTalkAddress(network: 100, node: 20, socket: 201)

    // MARK: - Helpers

    private func sentPackets(from actions: [ADSPAction]) -> [(packet: ADSPPacket, to: AppleTalkAddress)] {
        actions.compactMap {
            if case .send(let pkt, let dest) = $0 { return (pkt, dest) }
            return nil
        }
    }

    private func openPair(
        clientConfig: ADSPConfiguration = .standard,
        serverConfig: ADSPConfiguration = .standard,
        clientRecvSeq: UInt32 = 0,
        serverRecvSeq: UInt32 = 0,
        clientAttnRecvSeq: UInt32 = 0,
        serverAttnRecvSeq: UInt32 = 0
    ) throws -> (client: ADSPStateMachine, server: ADSPStateMachine) {
        var client = ADSPStateMachine(
            localConnID: 100,
            configuration: clientConfig,
            initialRecvSeq: clientRecvSeq,
            initialAttnRecvSeq: clientAttnRecvSeq
        )
        var server = ADSPStateMachine(
            localConnID: 200,
            configuration: serverConfig,
            initialRecvSeq: serverRecvSeq,
            initialAttnRecvSeq: serverAttnRecvSeq
        )

        let a1 = client.initiateOpen(to: serverAddr)
        let openReq = try #require(sentPackets(from: a1).first?.packet)
        let a2 = server.acceptOpenRequest(openReq, from: clientAddr)
        let openReqAck = try #require(sentPackets(from: a2).first?.packet)
        let a3 = client.receive(packet: openReqAck, from: serverAddr)
        #expect(a3.contains(.opened))
        let openAck = try #require(sentPackets(from: a3).first?.packet)
        let a4 = server.receive(packet: openAck, from: clientAddr)
        #expect(a4.contains(.opened))

        #expect(client.state == .open)
        #expect(server.state == .open)
        return (client, server)
    }

    // MARK: - 32-bit Modular Arithmetic Wraparound

    @Test func sequenceModularArithmeticWraparound() {
        let before: UInt32 = 0xFFFFFFF0
        let edge: UInt32 = 0xFFFFFFFF
        let zero: UInt32 = 0x00000000
        let after: UInt32 = 0x00000010

        #expect(ADSPSequence.lessThan(before, edge))
        #expect(ADSPSequence.lessThan(before, zero))
        #expect(ADSPSequence.lessThan(before, after))
        #expect(ADSPSequence.lessThan(edge, zero))
        #expect(ADSPSequence.lessThan(edge, after))
        #expect(ADSPSequence.greaterThan(after, before))
        #expect(ADSPSequence.distance(from: before, to: after) == 0x20)
        #expect(ADSPSequence.distance(from: after, to: before) == -0x20)

        #expect(ADSPSequence.inClosedRange(before, from: before, to: after))
        #expect(ADSPSequence.inClosedRange(edge, from: before, to: after))
        #expect(ADSPSequence.inClosedRange(zero, from: before, to: after))
        #expect(ADSPSequence.inClosedRange(after, from: before, to: after))
        #expect(!ADSPSequence.inClosedRange(0xFFFFFFEF, from: before, to: after))
        #expect(!ADSPSequence.inClosedRange(0x00000011, from: before, to: after))
    }

    @Test func dataTransferAndOutOfOrderReassemblyAcross32BitWraparound() throws {
        // Start server's expected receive sequence right below 2^32 wraparound.
        var clientConfig = ADSPConfiguration.standard
        clientConfig.initialCongestionWindowPackets = 4
        var (client, server) = try openPair(clientConfig: clientConfig, serverRecvSeq: 0xFFFFFFF0)
        #expect(client.sendSeq == 0xFFFFFFF0)
        #expect(server.recvSeq == 0xFFFFFFF0)

        // Enqueue 3 separate chunks crossing 0xFFFFFFFF -> 0x00000000 -> 0x00000010:
        // [0xFFFFFFF0..<0xFFFFFFFC] (12 bytes), [0xFFFFFFFC..<0x00000008] (12 bytes), [0x00000008..<0x00000014] (12 bytes + EOM)
        let part1 = Data("ABCDEFGHIJKL".utf8)
        let part2 = Data("0123456789ab".utf8)
        let part3 = Data("cdefghijklmn".utf8)

        let p1 = try #require(sentPackets(from: client.enqueueSend(part1)).first?.packet)
        let p2 = try #require(sentPackets(from: client.enqueueSend(part2)).first?.packet)
        let p3 = try #require(sentPackets(from: client.enqueueSend(part3, eom: true)).first?.packet)

        #expect(p1.header.firstByteSeq == 0xFFFFFFF0)
        #expect(p2.header.firstByteSeq == 0xFFFFFFFC)
        #expect(p3.header.firstByteSeq == 0x00000008)
        #expect(client.sendSeq == 0x00000015) // 36 bytes + 1 EOM

        // Deliver out of order: p3, then p2, then p1!
        let r3 = server.receive(packet: p3, from: clientAddr)
        #expect(!r3.contains(.dataAvailable))
        #expect(server.recvSeq == 0xFFFFFFF0)

        let r2 = server.receive(packet: p2, from: clientAddr)
        #expect(!r2.contains(.dataAvailable))
        #expect(server.recvSeq == 0xFFFFFFF0)

        let r1 = server.receive(packet: p1, from: clientAddr)
        #expect(r1.contains(.dataAvailable))
        #expect(server.recvSeq == 0x00000015)

        let (chunk, _) = server.consumeReceived(maxBytes: 100)
        #expect(chunk == ADSPReceivedData(data: part1 + part2 + part3, eom: true))

        // ACK wraps back to client cleanly.
        let ack = try #require(sentPackets(from: r1).first?.packet)
        #expect(ack.header.nextRecvSeq == 0x00000015)
        _ = client.receive(packet: ack, from: serverAddr)
        #expect(client.firstRtmtSeq == 0x00000015)
        #expect(client.isSendQueueEmpty)
    }

    // MARK: - Open Handshake Variants

    @Test func threeWayOpenAndAlternateSocketHandoff() throws {
        var client = ADSPStateMachine(localConnID: 11)
        var server = ADSPStateMachine(localConnID: 22)

        let a1 = client.initiateOpen(to: serverAddr)
        let req = try #require(sentPackets(from: a1).first?.packet)
        #expect(req.header.descriptor.controlCode == .openRequest)

        // Server answers from altServerAddr (Inside AppleTalk Fig. 12-17).
        let a2 = server.acceptOpenRequest(req, from: clientAddr)
        let reqAck = try #require(sentPackets(from: a2).first?.packet)
        #expect(reqAck.header.descriptor.controlCode == .openRequestAndAck)

        let a3 = client.receive(packet: reqAck, from: altServerAddr)
        #expect(client.state == .open)
        #expect(client.remoteAddress == altServerAddr)
        let openAck = try #require(sentPackets(from: a3).first?.packet)
        #expect(sentPackets(from: a3).first?.to == altServerAddr)
        #expect(openAck.header.descriptor.controlCode == .openAck)

        let a4 = server.receive(packet: openAck, from: clientAddr)
        #expect(server.state == .open)
        #expect(a4.contains(.opened))
    }

    @Test func openDenialAndAddressFilterRejection() throws {
        // Explicit OpenDenial from server.
        var client = ADSPStateMachine(localConnID: 33)
        _ = client.initiateOpen(to: serverAddr)
        let denial = ADSPPacket.openDenial(destinationConnID: 33)
        let res = client.receive(packet: denial, from: serverAddr)
        #expect(client.state == .closed)
        #expect(res.contains(.closed(.connectionDenied)))

        // Address filter rejects alternate-socket reply (Inside AppleTalk Fig. 12-19).
        var filteredClient = ADSPStateMachine(localConnID: 44)
        let req = try #require(sentPackets(from: filteredClient.initiateOpen(to: serverAddr, addressFilter: serverAddr)).first?.packet)
        var server = ADSPStateMachine(localConnID: 55)
        let reqAck = try #require(sentPackets(from: server.acceptOpenRequest(req, from: clientAddr)).first?.packet)

        let rejectActions = filteredClient.receive(packet: reqAck, from: altServerAddr)
        #expect(filteredClient.state == .closed)
        #expect(rejectActions.contains(.closed(.connectionDenied)))
        let sentDenial = try #require(sentPackets(from: rejectActions).first?.packet)
        #expect(sentDenial.header.descriptor.controlCode == .openDenial)
        if case .open(let params) = sentDenial.body {
            #expect(params.destinationConnID == 55)
        } else {
            Issue.record("Expected openDenial body")
        }

        // Incompatible protocol version rejected with OpenDenial.
        var passive = ADSPStateMachine(localConnID: 66)
        let badVersionReq = ADSPPacket.open(
            code: .openRequest,
            sourceConnID: 77,
            firstByteSeq: 0,
            nextRecvSeq: 0,
            recvWindow: 1024,
            parameters: ADSPOpenParameters(version: 0x0200, destinationConnID: 0, attnRecvSeq: 0)
        )
        let badActions = passive.acceptOpenRequest(badVersionReq, from: clientAddr)
        #expect(passive.state == .closed)
        #expect(badActions.contains(.closed(.versionMismatch(0x0200))))
        #expect(sentPackets(from: badActions).first?.packet.header.descriptor.controlCode == .openDenial)
    }

    @Test func simultaneousOpenAndRetryWithOpenReqAck() throws {
        var peerA = ADSPStateMachine(localConnID: 10)
        var peerB = ADSPStateMachine(localConnID: 20)

        let reqA = try #require(sentPackets(from: peerA.initiateOpen(to: serverAddr)).first?.packet)
        let reqB = try #require(sentPackets(from: peerB.initiateOpen(to: clientAddr)).first?.packet)

        // Both receive the other's OpenReq -> .openingSimultaneous + OpenAck.
        let ackFromA = try #require(sentPackets(from: peerA.receive(packet: reqB, from: serverAddr)).first?.packet)
        let ackFromB = try #require(sentPackets(from: peerB.receive(packet: reqA, from: clientAddr)).first?.packet)
        #expect(peerA.state == .openingSimultaneous)
        #expect(peerB.state == .openingSimultaneous)
        #expect(ackFromA.header.descriptor.controlCode == .openAck)
        #expect(ackFromB.header.descriptor.controlCode == .openAck)

        // Simulate ackFromA getting lost -> peerA timer fires and sends OpenReqAck (Fig. 12-13).
        let retryFromA = try #require(sentPackets(from: peerA.onOpenTimerExpired()).first?.packet)
        #expect(retryFromA.header.descriptor.controlCode == .openRequestAndAck)

        // peerB receives OpenReqAck -> transitions to .open and sends OpenAck.
        let bOpenActions = peerB.receive(packet: retryFromA, from: clientAddr)
        #expect(peerB.state == .open)
        #expect(bOpenActions.contains(.opened))
        let finalAckFromB = try #require(sentPackets(from: bOpenActions).first?.packet)

        // peerA receives OpenAck -> transitions to .open.
        let aOpenActions = peerA.receive(packet: finalAckFromB, from: serverAddr)
        #expect(peerA.state == .open)
        #expect(aOpenActions.contains(.opened))
    }

    @Test func duplicateOpenRetransmitRecoveryWhenAlreadyOpen() throws {
        var client = ADSPStateMachine(localConnID: 100)
        var server = ADSPStateMachine(localConnID: 200)

        let req = try #require(sentPackets(from: client.initiateOpen(to: serverAddr)).first?.packet)
        let reqAck = try #require(sentPackets(from: server.acceptOpenRequest(req, from: clientAddr)).first?.packet)

        // Client receives OpenReqAck, assumes open, sends OpenAck (LOST!), then sends data (discarded by server).
        _ = client.receive(packet: reqAck, from: serverAddr)
        #expect(client.state == .open)
        #expect(server.state == .openingPassive)
        let earlyData = try #require(sentPackets(from: client.enqueueSend(Data("early".utf8))).first?.packet)
        #expect(server.receive(packet: earlyData, from: clientAddr).isEmpty)

        // Server open timer expires -> retransmits OpenReqAck (Fig. 12-15).
        let rtmtReqAck = try #require(sentPackets(from: server.onOpenTimerExpired()).first?.packet)
        #expect(rtmtReqAck.header.descriptor.controlCode == .openRequestAndAck)

        // Client is already open with recvSeq == 0 == rtmtReqAck.firstByteSeq:
        // must reply with OpenAck AND retransmit unacked "early" data!
        let recovery = client.receive(packet: rtmtReqAck, from: serverAddr)
        let sent = sentPackets(from: recovery)
        #expect(sent.count == 2)
        #expect(sent[0].packet.header.descriptor.controlCode == .openAck)
        #expect(sent[1].packet.body == .data(Data("early".utf8)))

        // Deliver both to server -> server opens and receives "early".
        _ = server.receive(packet: sent[0].packet, from: clientAddr)
        #expect(server.state == .open)
        _ = server.receive(packet: sent[1].packet, from: clientAddr)
        let (got, _) = server.consumeReceived(maxBytes: 64)
        #expect(got == ADSPReceivedData(data: Data("early".utf8), eom: false))

        // Now server sends data to client so client.recvSeq advances > 0; a late duplicate
        // OpenReqAck with firstByteSeq == 0 MUST be discarded (Fig. 12-16).
        let serverData = try #require(sentPackets(from: server.enqueueSend(Data("hi".utf8))).first?.packet)
        _ = client.receive(packet: serverData, from: serverAddr)
        #expect(client.recvSeq == 2)
        #expect(client.receive(packet: rtmtReqAck, from: serverAddr).isEmpty)
    }

    @Test func openRetryExhaustionTimesOut() {
        var config = ADSPConfiguration.standard
        config.maxOpenRetries = 2
        var client = ADSPStateMachine(localConnID: 1, configuration: config)
        _ = client.initiateOpen(to: serverAddr)

        let r1 = client.onOpenTimerExpired()
        #expect(sentPackets(from: r1).count == 1)
        #expect(client.state == .openingActive)

        let r2 = client.onOpenTimerExpired()
        #expect(sentPackets(from: r2).count == 1)
        #expect(client.state == .openingActive)

        let r3 = client.onOpenTimerExpired()
        #expect(client.state == .closed)
        #expect(r3.contains(.closed(.openTimedOut)))
    }

    // MARK: - Probe & Close Advice

    @Test func probeKeepaliveAndHalfOpenTeardown() throws {
        var (client, _) = try openPair()

        // Expirations 1, 2, 3 emit Probe (0xC0).
        for attempt in 1...3 {
            let actions = client.onProbeTimerExpired()
            let pkt = try #require(sentPackets(from: actions).first?.packet)
            #expect(pkt.header.descriptor == .probe)
            #expect(client.state == .open)
            #expect(client.probeMissedCount == attempt)
        }

        // Receiving a valid Ack resets probeMissedCount back to 0.
        let reply = ADSPPacket.control(.probeOrAck, sourceConnID: 200, firstByteSeq: 0, nextRecvSeq: 0, recvWindow: 8192)
        _ = client.receive(packet: reply, from: serverAddr)
        #expect(client.probeMissedCount == 0)

        // 4 consecutive misses tear down with CloseAdvice (0x85) + .connectionTimedOut (Fig. 12-6).
        _ = client.onProbeTimerExpired()
        _ = client.onProbeTimerExpired()
        _ = client.onProbeTimerExpired()
        let teardown = client.onProbeTimerExpired()
        #expect(client.state == .closed)
        #expect(teardown.contains(.closed(.connectionTimedOut)))
        #expect(sentPackets(from: teardown).first?.packet.header.descriptor.controlCode == .closeAdvice)
    }

    @Test func closeAdviceSequencingDefersUntilDelayedDataArrives() throws {
        var (client, server) = try openPair()

        let dataPkt = try #require(sentPackets(from: client.enqueueSend(Data("final".utf8))).first?.packet)
        // Force CloseAdvice at seq=5 before server receives dataPkt (0..<5).
        let closePkt = ADSPPacket.control(.closeAdvice, sourceConnID: 100, firstByteSeq: 5, nextRecvSeq: 0, recvWindow: 8192)

        // CloseAdvice arrives early: server must NOT close yet!
        let earlyClose = server.receive(packet: closePkt, from: clientAddr)
        #expect(server.state == .open)
        #expect(!earlyClose.contains(.closed(nil)))

        // Delayed data packet arrives: server delivers data AND transitions to closed!
        let arrived = server.receive(packet: dataPkt, from: clientAddr)
        #expect(server.state == .closed)
        #expect(server.isPeerClosed)
        #expect(arrived.contains(.dataAvailable))
        #expect(arrived.contains(.closed(nil)))

        // Already-received data remains readable before EOF.
        let (chunk, _) = server.consumeReceived(maxBytes: 64)
        #expect(chunk == ADSPReceivedData(data: Data("final".utf8), eom: false))
        #expect(server.consumeReceived(maxBytes: 64).chunk == nil)
    }

    // MARK: - Sliding Window, Zero Window, Multi-Segment & Retransmission

    @Test func zeroWindowStallProbeAndResumePlusNonShrinkingWindow() throws {
        var serverConfig = ADSPConfiguration.standard
        serverConfig.receiveBufferSize = 10
        var (client, server) = try openPair(serverConfig: serverConfig)

        // Client tries to send 15 bytes + EOM (16 seq units) into a 10-byte receive window.
        let payload = Data("0123456789ABCDE".utf8)
        let firstBurst = client.enqueueSend(payload, eom: true)
        let pkt1 = try #require(sentPackets(from: firstBurst).first?.packet)
        #expect(pkt1.body == .data(Data("0123456789".utf8)))
        #expect(!pkt1.header.descriptor.isEOM)
        #expect(pkt1.header.descriptor.isAckRequest) // window full -> requests ACK

        // Server receives 10 bytes -> RecvWdw drops to 0 and replies with Ack(ack=10, wdw=0).
        let serverAck1 = try #require(sentPackets(from: server.receive(packet: pkt1, from: clientAddr)).first?.packet)
        #expect(serverAck1.header.nextRecvSeq == 10)
        #expect(serverAck1.header.recvWindow == 0)

        // Client processes zero-window ACK: firstRtmtSeq == 10 == sendSeq == sendWindowEnd,
        // still has 6 unsent sequence units ("ABCDE" + EOM).
        _ = client.receive(packet: serverAck1, from: serverAddr)
        #expect(client.firstRtmtSeq == 10)
        #expect(client.sendSeq == 10)
        #expect(client.hasUnsentSendData)

        // Retransmit timer while blocked on zero window emits a Probe (0xC0).
        let zeroProbe = try #require(sentPackets(from: client.onRetransmitTimerExpired()).first?.packet)
        #expect(zeroProbe.header.descriptor == .probe)

        // Server app reads 5 bytes -> RecvWdw opens from 0 to 5 -> emits unsolicited Ack(ack=10, wdw=5).
        let (got1, reopenActions1) = server.consumeReceived(maxBytes: 5)
        #expect(got1 == ADSPReceivedData(data: Data("01234".utf8), eom: false))
        let reopenAck1 = try #require(sentPackets(from: reopenActions1).first?.packet)
        #expect(reopenAck1.header.recvWindow == 5)

        // Client sends the remaining 5 bytes ("ABCDE"), NOT the EOM yet because window is 5!
        let nextBurst = client.receive(packet: reopenAck1, from: serverAddr)
        let pkt2 = try #require(sentPackets(from: nextBurst).first?.packet)
        #expect(pkt2.body == .data(Data("ABCDE".utf8)))
        #expect(!pkt2.header.descriptor.isEOM)

        // Reordered stale ACK with smaller window MUST NOT shrink client.sendWindowEnd (p. 12-9).
        let savedWindowEnd = client.sendWindowEnd
        _ = client.receive(packet: serverAck1, from: serverAddr)
        #expect(client.sendWindowEnd == savedWindowEnd)

        // Deliver pkt2 to server, then read remaining 10 bytes -> opens window for the 0-byte EOM!
        _ = server.receive(packet: pkt2, from: clientAddr)
        let (got2, reopenActions2) = server.consumeReceived(maxBytes: 10)
        #expect(got2 == ADSPReceivedData(data: Data("56789ABCDE".utf8), eom: false))
        let reopenAck2 = try #require(sentPackets(from: reopenActions2).first?.packet)

        let eomBurst = client.receive(packet: reopenAck2, from: serverAddr)
        let eomPkt = try #require(sentPackets(from: eomBurst).first?.packet)
        #expect(eomPkt.body == .data(Data()))
        #expect(eomPkt.header.descriptor.isEOM)
        #expect(eomPkt.header.firstByteSeq == 15)

        _ = server.receive(packet: eomPkt, from: clientAddr)
        let (got3, _) = server.consumeReceived(maxBytes: 10)
        #expect(got3 == ADSPReceivedData(data: Data(), eom: true))
    }

    @Test func multiSegmentDropRetransmitAndRetransmitAdvice() throws {
        var config = ADSPConfiguration.standard
        config.retransmitAdviceThreshold = 2
        config.initialCongestionWindowPackets = 4
        var (client, server) = try openPair(clientConfig: config, serverConfig: config)

        // 1500 bytes splits into 3 segments: 572 + 572 + 356 (+ EOM).
        let big = Data((0..<1500).map { UInt8($0 & 0xFF) })
        let packets = sentPackets(from: client.enqueueSend(big, eom: true)).map(\.packet)
        #expect(packets.count == 3)
        #expect(packets[0].header.firstByteSeq == 0)
        #expect(packets[1].header.firstByteSeq == 572)
        #expect(packets[2].header.firstByteSeq == 1144)
        #expect(packets[2].header.descriptor.isEOM)

        // Drop packets[0], deliver packets[1] and packets[2] out of order -> triggers RetransmitAdvice (0x88)!
        _ = server.receive(packet: packets[1], from: clientAddr)
        let adviceActions = server.receive(packet: packets[2], from: clientAddr)
        let advicePkt = try #require(sentPackets(from: adviceActions).first?.packet)
        #expect(advicePkt.header.descriptor.controlCode == .retransmitAdvice)
        #expect(advicePkt.header.nextRecvSeq == 0)

        // Client immediately retransmits upon receiving RetransmitAdvice.
        let rtmtPackets = sentPackets(from: client.receive(packet: advicePkt, from: serverAddr)).map(\.packet)
        #expect(rtmtPackets.first?.header.firstByteSeq == 0)

        // Deliver only the missing first packet -> server merges buffered segments 2 & 3!
        let merged = server.receive(packet: rtmtPackets[0], from: clientAddr)
        #expect(merged.contains(.dataAvailable))
        #expect(server.recvSeq == 1501)

        let (received, _) = server.consumeReceived(maxBytes: 2000)
        #expect(received == ADSPReceivedData(data: big, eom: true))
    }

    // MARK: - Forward Reset

    @Test func forwardResetDiscardsQueuesAndValidatesRange() throws {
        var clientConfig = ADSPConfiguration.standard
        clientConfig.initialCongestionWindowPackets = 4
        var (client, server) = try openPair(clientConfig: clientConfig)

        // Client sends two segments; server receives segment 1 (unread) and segment 2 is dropped.
        let segs = sentPackets(from: client.enqueueSend(Data(repeating: 0x11, count: 600))).map(\.packet)
        #expect(segs.count == 2)
        _ = server.receive(packet: segs[0], from: clientAddr)
        #expect(server.hasReadableData)
        #expect(server.recvSeq == 572)

        // Client initiates Forward Reset (0x86) at sendSeq = 600.
        let resetActions = client.initiateForwardReset()
        #expect(client.isSendQueueEmpty)
        #expect(client.pendingForwardResetSeq == 600)
        let resetPkt = try #require(sentPackets(from: resetActions).first?.packet)
        #expect(resetPkt.header.descriptor.controlCode == .forwardReset)
        #expect(resetPkt.header.firstByteSeq == 600)

        // Out-of-range Forward Reset (far past RecvSeq + RecvWdw) is disregarded
        // but MUST still reply with ForwardResetAck carrying unchanged RecvSeq (p. 12-10).
        let bogusReset = ADSPPacket.control(.forwardReset, sourceConnID: 100, firstByteSeq: 100_000, nextRecvSeq: 0, recvWindow: 8192)
        let bogusReplyActions = server.receive(packet: bogusReset, from: clientAddr)
        #expect(!bogusReplyActions.contains(.forwardResetReceived))
        #expect(server.recvSeq == 572)
        #expect(server.hasReadableData)
        let bogusAck = try #require(sentPackets(from: bogusReplyActions).first?.packet)
        #expect(bogusAck.header.descriptor.controlCode == .forwardResetAck)
        #expect(bogusAck.header.nextRecvSeq == 572)

        // Real Forward Reset at 600 (within [572, 572 + RecvWdw]) clears server queue and advances recvSeq to 600.
        let realReplyActions = server.receive(packet: resetPkt, from: clientAddr)
        #expect(realReplyActions.contains(.forwardResetReceived))
        #expect(!server.hasReadableData)
        #expect(server.recvSeq == 600)
        let realAck = try #require(sentPackets(from: realReplyActions).first?.packet)
        #expect(realAck.header.descriptor.controlCode == .forwardResetAck)
        #expect(realAck.header.nextRecvSeq == 600)

        // Client receives ForwardResetAck -> completes Forward Reset and can send fresh data at seq 600.
        let acked = client.receive(packet: realAck, from: serverAddr)
        #expect(acked.contains(.forwardResetAcknowledged))
        #expect(client.pendingForwardResetSeq == nil)

        let fresh = try #require(sentPackets(from: client.enqueueSend(Data("after".utf8), eom: true)).first?.packet)
        #expect(fresh.header.firstByteSeq == 600)
        _ = server.receive(packet: fresh, from: clientAddr)
        let (got, _) = server.consumeReceived(maxBytes: 32)
        #expect(got == ADSPReceivedData(data: Data("after".utf8), eom: true))
    }

    // MARK: - Attention Messages

    @Test func attentionOutOfBandStopAndWaitAndDuplicateHandling() throws {
        var serverConfig = ADSPConfiguration.standard
        serverConfig.receiveBufferSize = 4
        var (client, server) = try openPair(
            serverConfig: serverConfig,
            serverAttnRecvSeq: 0xFFFFFFFF
        )

        // Fill server's data window completely to 0!
        let fillPkt = try #require(sentPackets(from: client.enqueueSend(Data("1234".utf8))).first?.packet)
        let zeroAck = try #require(sentPackets(from: server.receive(packet: fillPkt, from: clientAddr)).first?.packet)
        #expect(zeroAck.header.recvWindow == 0)
        _ = client.receive(packet: zeroAck, from: serverAddr)

        // Attention MUST still flow while data window == 0, AND wrap 0xFFFFFFFF -> 0x00000000!
        let msg = ADSPAttentionMessage(code: 0x0400, data: Data("URGENT".utf8))
        let attnActions = try client.sendAttention(msg)
        let attnPkt = try #require(sentPackets(from: attnActions).first?.packet)
        #expect(attnPkt.header.descriptor == .attentionData)
        #expect(attnPkt.header.firstByteSeq == 0xFFFFFFFF)
        #expect(attnPkt.header.recvWindow == 0)

        // Second attention while first is in flight is rejected (stop-and-wait).
        #expect(throws: ADSPError.self) {
            _ = try client.sendAttention(ADSPAttentionMessage(code: 0x0001))
        }

        // Server accepts attention, increments attnRecvSeq 0xFFFFFFFF -> 0, replies with AttentionAck (0x90).
        let serverAttnActions = server.receive(packet: attnPkt, from: clientAddr)
        #expect(serverAttnActions.contains(.attentionReceived(msg)))
        #expect(server.attnRecvSeq == 0)
        let attnAck = try #require(sentPackets(from: serverAttnActions).first?.packet)
        #expect(attnAck.header.descriptor == .attentionAck)
        #expect(attnAck.header.nextRecvSeq == 0)

        // Simulate attnAck lost -> client retransmits attnPkt -> server must NOT deliver a
        // duplicate, yet MUST still reply with AttentionAck carrying attnRecvSeq == 0.
        let rtmtAttn = try #require(sentPackets(from: client.onAttentionTimerExpired()).first?.packet)
        let dupActions = server.receive(packet: rtmtAttn, from: clientAddr)
        #expect(!dupActions.contains(.attentionReceived(msg)))
        let dupAck = try #require(sentPackets(from: dupActions).first?.packet)
        #expect(dupAck.header.descriptor == .attentionAck)
        #expect(dupAck.header.nextRecvSeq == 0)

        // Client receives AttentionAck -> advances attnSendSeq to 0 without disturbing data window!
        let dataWindowBefore = client.sendWindowEnd
        let clientAckActions = client.receive(packet: dupAck, from: serverAddr)
        #expect(clientAckActions.contains(.attentionAcknowledged))
        #expect(client.attnSendSeq == 0)
        #expect(client.inFlightAttention == nil)
        #expect(client.sendWindowEnd == dataWindowBefore)
    }

    @Test func outOfRangeAckAndOutOfWindowCloseAdviceAreIgnored() throws {
        var serverConfig = ADSPConfiguration.standard
        serverConfig.receiveBufferSize = 100
        var (client, server) = try openPair(serverConfig: serverConfig)

        // Out-of-range PktNextRecvSeq (ahead of client.sendSeq) MUST NOT advance sendWindowEnd (p. 12-8).
        let windowBefore = client.sendWindowEnd
        let bogusAck = ADSPPacket.control(
            .probeOrAck,
            sourceConnID: 200,
            firstByteSeq: 0,
            nextRecvSeq: 50_000,
            recvWindow: 100
        )
        _ = client.receive(packet: bogusAck, from: serverAddr)
        #expect(client.firstRtmtSeq == 0)
        #expect(client.sendWindowEnd == windowBefore)

        // Wildly out-of-window CloseAdvice MUST NOT pin a deferred close on server (p. 12-39).
        let bogusClose = ADSPPacket.control(
            .closeAdvice,
            sourceConnID: 100,
            firstByteSeq: 500_000,
            nextRecvSeq: 0,
            recvWindow: 100
        )
        let closeActions = server.receive(packet: bogusClose, from: clientAddr)
        #expect(server.state == .open)
        #expect(closeActions.isEmpty)
    }

    @Test func boundedAttentionBufferDiscardsWithoutAdvancingSeqUntilConsumed() throws {
        var serverConfig = ADSPConfiguration.standard
        serverConfig.maxBufferedAttentions = 1
        var (client, server) = try openPair(serverConfig: serverConfig)

        // Attention #1 fills server's 1-slot buffer and advances attnRecvSeq 0 -> 1.
        let m1 = ADSPAttentionMessage(code: 0x0010, data: Data("first".utf8))
        let p1 = try #require(sentPackets(from: try client.sendAttention(m1)).first?.packet)
        let r1 = server.receive(packet: p1, from: clientAddr)
        #expect(r1.contains(.attentionReceived(m1)))
        #expect(server.attnRecvSeq == 1)
        #expect(server.bufferedAttentionCount == 1)
        let ack1 = try #require(sentPackets(from: r1).first?.packet)
        _ = client.receive(packet: ack1, from: serverAddr)
        #expect(client.attnSendSeq == 1)

        // Attention #2 arrives while server buffer is STILL full (m1 unread):
        // Per Ch. 12 p. 12-21, server discards m2 WITHOUT incrementing attnRecvSeq and ACKs 1.
        let m2 = ADSPAttentionMessage(code: 0x0020, data: Data("second".utf8))
        let p2 = try #require(sentPackets(from: try client.sendAttention(m2)).first?.packet)
        let r2 = server.receive(packet: p2, from: clientAddr)
        #expect(!r2.contains(.attentionReceived(m2)))
        #expect(server.attnRecvSeq == 1)
        #expect(server.bufferedAttentionCount == 1)
        let nack2 = try #require(sentPackets(from: r2).first?.packet)
        #expect(nack2.header.nextRecvSeq == 1)

        // Client sees unchanged attnRecvSeq == 1 -> keeps m2 in flight and retransmits on timer.
        let c2 = client.receive(packet: nack2, from: serverAddr)
        #expect(!c2.contains(.attentionAcknowledged))
        #expect(client.inFlightAttention == m2)

        // Server drains m1 -> frees the buffer slot -> retransmitted m2 is accepted and ACKed with 2!
        #expect(server.consumeReceivedAttention() == m1)
        #expect(server.bufferedAttentionCount == 0)
        let rtmt2 = try #require(sentPackets(from: client.onAttentionTimerExpired()).first?.packet)
        let r2Retry = server.receive(packet: rtmt2, from: clientAddr)
        #expect(r2Retry.contains(.attentionReceived(m2)))
        #expect(server.attnRecvSeq == 2)
        let ack2 = try #require(sentPackets(from: r2Retry).first?.packet)
        #expect(ack2.header.nextRecvSeq == 2)

        let c2Done = client.receive(packet: ack2, from: serverAddr)
        #expect(c2Done.contains(.attentionAcknowledged))
        #expect(client.attnSendSeq == 2)
        #expect(server.consumeReceivedAttention() == m2)
    }

    @Test("State machine drops inbound Attention & AttentionAck with non-zero PktAttnRecvWdw (.DSP FUN_0000185a)")
    func stateMachineDropsNonZeroAttentionRecvWindow() throws {
        var (client, server) = try openPair()
        let msg = ADSPAttentionMessage(code: 0x0042, data: Data("ping".utf8))
        let badAttn = ADSPPacket(
            header: ADSPHeader(
                sourceConnID: client.localConnID,
                firstByteSeq: 0,
                nextRecvSeq: 0,
                recvWindow: 128, // illegal non-zero PktAttnRecvWdw
                descriptor: .attentionData
            ),
            body: .attention(msg)
        )
        let actions = server.receive(packet: badAttn, from: clientAddr)
        #expect(actions.isEmpty)
        #expect(server.attnRecvSeq == 0)
        #expect(!server.hasReadableAttention)

        // Also verify AttentionAck with non-zero recvWindow does NOT acknowledge in-flight attention.
        _ = try client.sendAttention(msg)
        let badAck = ADSPPacket(
            header: ADSPHeader(
                sourceConnID: server.localConnID,
                firstByteSeq: 0,
                nextRecvSeq: 1,
                recvWindow: 1,
                descriptor: .attentionAck
            ),
            body: .attentionAck
        )
        let ackActions = client.receive(packet: badAck, from: serverAddr)
        #expect(ackActions.isEmpty)
        #expect(client.inFlightAttention == msg)
        #expect(client.attnSendSeq == 0)
    }

    @Test("Jacobson SRTT/RTTVAR, RTO backoff, and adaptive cwnd match .DSP FUN_000019a4 & OTLib$adsp FUN_10002b8c")
    func jacobsonRTTAndAdaptiveCongestionWindow() throws {
        // Verify authentic .DSP default initial retransmit interval (5.0 s) and cwnd (1..50).
        #expect(ADSPConfiguration.standard.retransmitInterval == .seconds(5))
        #expect(ADSPConfiguration.standard.initialCongestionWindowPackets == 1)
        #expect(ADSPConfiguration.standard.maxCongestionWindowPackets == 50)

        var (client, server) = try openPair()
        #expect(client.currentRetransmitInterval == .seconds(5))
        #expect(client.congestionWindowPackets == 1)

        // Enqueue 3 full segments (1500 B); with initial cwnd == 1, only 1 packet goes out first!
        let payload = Data(repeating: 0x5A, count: 1500)
        let burst1 = sentPackets(from: client.enqueueSend(payload, eom: true)).map(\.packet)
        #expect(burst1.count == 1)
        #expect(burst1[0].header.descriptor.isAckRequest)

        // Deliver packet 1 to server and return ACK -> cwnd grows 1 -> 2 and remaining 2 packets flush!
        let srvAck1 = try #require(sentPackets(from: server.receive(packet: burst1[0], from: clientAddr)).first?.packet)
        let burst2 = sentPackets(from: client.receive(packet: srvAck1, from: serverAddr)).map(\.packet)
        #expect(client.congestionWindowPackets == 2)
        #expect(burst2.count == 2)

        // Record unambiguous RTT samples: first 400 ms -> SRTT=400ms, RTTVAR=200ms, RTO = 400 + 2*200 = 800ms
        client.recordRTTSample(.milliseconds(400))
        #expect(client.smoothedRTT == .milliseconds(400))
        #expect(client.rttVariance == .milliseconds(200))
        #expect(client.currentRetransmitInterval == .milliseconds(800))

        // Second sample 400 ms reduces variance: rttvar = 200 + (0 - 200)/4 = 150ms -> RTO = 400 + 300 = 700ms
        client.recordRTTSample(.milliseconds(400))
        #expect(client.smoothedRTT == .milliseconds(400))
        #expect(client.rttVariance == .milliseconds(150))
        #expect(client.currentRetransmitInterval == .milliseconds(700))

        // Retransmit timeout halves cwnd (2 -> 1) and doubles RTO (700ms -> 1400ms)!
        let rtmt = sentPackets(from: client.onRetransmitTimerExpired()).map(\.packet)
        #expect(rtmt.count == 1)
        #expect(client.congestionWindowPackets == 1)
        #expect(client.currentRetransmitInterval == .milliseconds(1400))
    }
}
