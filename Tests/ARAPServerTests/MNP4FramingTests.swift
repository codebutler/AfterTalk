// MNP4FramingTests.swift
// ARAPServerTests
//
// Unit tests for authentic Apple OTLib$AR2 / MNP4 async framing
// (SOH ESC STX = 0x01 0x1B 0x02, ESC stuffing 0x1B 0x1B, ESC ETX = 0x1B 0x03,
// CRC-16-IBM 0xA001 LSB-first), asymmetric LT direction types (client 0x84 vs
// server 0x04), LR V.42bis TLV skipping, and the 3-way LR -> LR -> LA link FSM.

import Foundation
import Testing
@testable import ARAPServer

@Suite("Apple AR2 / MNP4 Framing & Reliable Link Tests")
struct MNP4FramingTests {

    @Test("Async framer uses authentic OTLib_AR2 SOH ESC STX (0x01 0x1B 0x02) and ESC stuffing")
    func byteByByteEscapingAndFraming() {
        // Payload deliberately packed with every control delimiter (0x01, 0x1B, 0x02, 0x03)
        // plus legacy standard MNP4 bytes (0x16, 0x10) which must NOT be stuffed.
        let payload = Data([
            0x02, 0x84, 0x01,
            MNP4Constants.soh, MNP4Constants.esc, MNP4Constants.esc, MNP4Constants.stx,
            MNP4Constants.etx, 0x1B, 0x03, 0x1B, 0x02, 0x16, 0x10, 0xFF, 0x00,
        ])
        let wire = MNP4AsyncFramer.encodeFrame(payload)

        // Verify exact OTLib_AR2.pef FUN_100004f4 start delimiter: 0x01 0x1B 0x02
        #expect(wire.prefix(3) == Data([0x01, 0x1B, 0x02]))
        // Verify exact end delimiter 0x1B 0x03 immediately before the 2-byte LSB-first CRC-16
        let endMarkerStart = wire.count - 4
        #expect(wire[endMarkerStart] == 0x1B)
        #expect(wire[endMarkerStart + 1] == 0x03)
        let expectedCRC = MNP4CRC16.computeForFrame(payload)
        #expect(wire[wire.count - 2] == UInt8(expectedCRC & 0xFF))
        #expect(wire[wire.count - 1] == UInt8((expectedCRC >> 8) & 0xFF))

        // Prepend random line noise (including extra SOH and legacy SYN DLE STX) and feed byte-by-byte.
        var noisyWire = Data([0xAA, 0x55, 0x16, 0x10, 0x02, 0x01, 0x99, 0x00, 0x01])
        noisyWire.append(wire)

        var framer = MNP4AsyncFramer()
        var decoded: [MNP4FramerEvent] = []
        for byte in noisyWire {
            decoded.append(contentsOf: framer.feed([byte]))
        }

        #expect(decoded == [.frame(payload)])
    }

    @Test("Legacy standard MNP4 SYN DLE STX (0x16 0x10 0x02) frames are ignored by OTLib_AR2 framer")
    func legacySynDleStxIgnored() {
        let legacyFrame = Data([0x16, 0x10, 0x02, 0x02, 0x04, 0x01, 0x41, 0x10, 0x03, 0x00, 0x00])
        var framer = MNP4AsyncFramer()
        let events = framer.feed(legacyFrame)
        #expect(events.isEmpty)
        #expect(framer.isInFrame == false)
    }

    @Test("CRC-16-IBM mismatch is detected and framer recovers cleanly on next valid frame")
    func crcMismatchDetectionAndRecovery() {
        let lpdu1 = Data([0x02, 0x84, 0x01, 0x41, 0x42, 0x43])
        let lpdu2 = Data([0x02, 0x84, 0x02, 0x58, 0x59, 0x5A])

        var badWire = MNP4AsyncFramer.encodeFrame(lpdu1)
        // Corrupt the final CRC MSB byte
        badWire[badWire.count - 1] ^= 0xFF

        let goodWire = MNP4AsyncFramer.encodeFrame(lpdu2)

        var combined = Data()
        combined.append(badWire)
        combined.append(goodWire)

        var framer = MNP4AsyncFramer()
        let events = framer.feed(combined)

        #expect(events.count == 2)
        if case .error(.crcMismatch) = events[0] {
            // Expected CRC error on corrupted first frame
        } else {
            Issue.record("Expected crcMismatch error, got \(events[0])")
        }
        #expect(events[1] == .frame(lpdu2))
    }

    @Test("LPDU codec round-trips asymmetric LT (client 0x84 vs server 0x04), LR, LD, LA, LN, and LNA")
    func lpduCodecRoundTrip() throws {
        let params = MNP4LinkParameters(
            framingMode: MNP4Constants.framingModeOctetOriented,
            windowSize: 8,
            maxInfoLength: 256,
            optimizationFlags: MNP4Constants.optimizationMaxInfo256 | MNP4Constants.optimizationFixedHeaders
        )
        let lr = MNP4LPDU.linkRequest(params)
        let lrWire = lr.encode()
        #expect(try MNP4LPDU.decode(lrWire) == lr)

        // Verify client LR containing V.42bis TLV 0x0E and MNP5 TLV 0x09 decodes cleanly
        var lrWithV42bis = Array(lrWire)
        lrWithV42bis.append(contentsOf: [0x09, 0x01, 0x10]) // TLV 9 (legacy V.42bis)
        lrWithV42bis.append(contentsOf: [0x0E, 0x04, 0x03, 0x00, 0x08, 0xFA]) // TLV 14 (V.42bis)
        lrWithV42bis[0] = UInt8(lrWithV42bis.count - 1)
        #expect(try MNP4LPDU.decode(Data(lrWithV42bis)) == lr)

        let ld = MNP4LPDU.linkDisconnect(reason: MNP4DisconnectReason.userInitiated.rawValue, userCode: 0x07)
        #expect(try MNP4LPDU.decode(ld.encode()) == ld)

        // Server LT (Answerer -> Client): wire type byte 0x04 (OTLib_AR2.pef FUN_100000c0)
        let ltPayload = Data("Hello Classic Mac".utf8)
        let serverLT = MNP4LPDU.linkTransfer(sequenceNumber: 42, payload: ltPayload, isOriginator: false)
        let serverStdWire = serverLT.encode(optimizedHeaders: false)
        let serverOptWire = serverLT.encode(optimizedHeaders: true)
        #expect(serverStdWire[1] == 0x04)
        #expect(serverOptWire[1] == 0x04)
        #expect(try MNP4LPDU.decode(serverStdWire) == serverLT)
        #expect(try MNP4LPDU.decode(serverOptWire) == serverLT)

        // Client LT (Originator -> Server): wire type byte 0x84 (OTLib_AR2.pef FUN_100000c0, FUN_100020ec)
        let clientLT = MNP4LPDU.linkTransfer(sequenceNumber: 42, payload: ltPayload, isOriginator: true)
        let clientStdWire = clientLT.encode(optimizedHeaders: false)
        let clientOptWire = clientLT.encode(optimizedHeaders: true)
        #expect(clientStdWire[1] == 0x84)
        #expect(clientOptWire[1] == 0x84)
        #expect(try MNP4LPDU.decode(clientStdWire) == clientLT)
        #expect(try MNP4LPDU.decode(clientOptWire) == clientLT)

        let la = MNP4LPDU.linkAcknowledgement(receiveSequence: 42, receiveCredit: 8)
        #expect(try MNP4LPDU.decode(la.encode(optimizedHeaders: false)) == la)
        #expect(try MNP4LPDU.decode(la.encode(optimizedHeaders: true)) == la)

        let ln = MNP4LPDU.linkAttention(sequenceNumber: 3, attentionType: 1)
        #expect(try MNP4LPDU.decode(ln.encode()) == ln)

        let lna = MNP4LPDU.linkAttentionAck(sequenceNumber: 3)
        #expect(try MNP4LPDU.decode(lna.encode()) == lna)
    }

    @Test("MNP4LinkStateMachine enforces 3-way LR->LR->LA handshake and asymmetric LT (accepts 0x84, transmits 0x04)")
    func linkStateMachineLifecycle() throws {
        var link = MNP4LinkStateMachine(localParameters: .arapDefault)
        #expect(link.state == .waitLR)

        // 1. Client sends LR proposing smaller window k=4 and maxInfo=64 with standard headers (opt=0)
        let clientParams = MNP4LinkParameters(
            framingMode: MNP4Constants.framingModeOctetOriented,
            windowSize: 4,
            maxInfoLength: 64,
            optimizationFlags: 0
        )
        let step1 = link.handleIncoming(.linkRequest(clientParams))
        // Per OTLib_AR2.pef FUN_10002290: server replies with LR and waits in .waitLA until client LA arrives.
        #expect(step1.linkEstablished == false)
        #expect(link.state == .waitLA)
        #expect(link.negotiatedParameters.windowSize == 4)
        #expect(link.negotiatedParameters.maxInfoLength == 64)
        #expect(link.negotiatedParameters.usesOptimizedHeaders == false)
        #expect(step1.framesToSend.count == 1)

        // 2. Client sends LA(N(R)=0, N(k)=4) completing the 3-way handshake (FUN_10002e04)
        let stepLA = link.handleIncoming(.linkAcknowledgement(receiveSequence: 0, receiveCredit: 4))
        #expect(stepLA.linkEstablished == true)
        #expect(link.state == .established)

        // 3. Server MUST drop a bogus 0x04 LT (isOriginator == false) per OTLib_AR2.pef FUN_100020ec
        let bogusStep = link.handleIncoming(.linkTransfer(sequenceNumber: 1, payload: Data([9, 9]), isOriginator: false))
        #expect(bogusStep.deliveredData.isEmpty)
        #expect(bogusStep.framesToSend.isEmpty)
        #expect(link.lastReceivedSequence == 0)

        // 4. Deliver an authentic client LT (0x84, isOriginator == true, seq=1) -> expects LA(N(R)=1, N(k)=4)
        let step2 = link.handleIncoming(.linkTransfer(sequenceNumber: 1, payload: Data([1, 2, 3]), isOriginator: true))
        #expect(step2.deliveredData == [Data([1, 2, 3])])
        #expect(step2.framesToSend.count == 1)
        var framer = MNP4AsyncFramer()
        let laEvents = framer.feed(step2.framesToSend[0])
        guard case .frame(let rawLA) = laEvents.first else {
            Issue.record("Expected framed LA")
            return
        }
        #expect(try MNP4LPDU.decode(rawLA) == .linkAcknowledgement(receiveSequence: 1, receiveCredit: 4))

        // 5. Outbound 150 bytes must segment into 3 server LT frames (64 + 64 + 22) with wire type 0x04!
        let outboundFrames = link.enqueueUserData(Data(repeating: 0xAB, count: 150))
        #expect(outboundFrames.count == 3)
        #expect(link.unacknowledgedCount == 3)
        #expect(link.retransmitUnackedFrames().count == 3)

        var txFramer = MNP4AsyncFramer()
        for (idx, frame) in outboundFrames.enumerated() {
            let evs = txFramer.feed(frame)
            guard case .frame(let rawLT) = evs.first else {
                Issue.record("Expected framed server LT #\(idx)")
                return
            }
            // Verify server transmitted 0x04 (Answerer LT), NOT 0x84!
            #expect(rawLT[1] == 0x04)
            guard case .linkTransfer(let seq, _, let isOrig) = try MNP4LPDU.decode(rawLT) else {
                Issue.record("Expected LT LPDU")
                return
            }
            #expect(seq == UInt8(idx + 1))
            #expect(isOrig == false)
        }

        // 6. Cumulative LA(N(R)=2) retires seq 1 & 2, leaving seq 3 unacked
        _ = link.handleIncoming(.linkAcknowledgement(receiveSequence: 2, receiveCredit: 4))
        #expect(link.unacknowledgedCount == 1)

        // 7. LA(N(R)=3) retires the final frame
        _ = link.handleIncoming(.linkAcknowledgement(receiveSequence: 3, receiveCredit: 4))
        #expect(link.unacknowledgedCount == 0)

        // 8. Disconnect via LD
        let stepLD = link.handleIncoming(.linkDisconnect(reason: MNP4DisconnectReason.userInitiated.rawValue, userCode: nil))
        #expect(stepLD.disconnectedReason == MNP4DisconnectReason.userInitiated.rawValue)
        #expect(link.state == .disconnected)
    }

    @Test("MNP4LinkStateMachine recovers cleanly if client LT(0x84) arrives while in waitLA")
    func waitLARecoveryOnClientLT() {
        var link = MNP4LinkStateMachine(localParameters: .arapDefault)
        _ = link.handleIncoming(.linkRequest(.arapDefault))
        #expect(link.state == .waitLA)

        // If client's initial LA was lost and LT(0x84, seq=1) arrives directly, promote to established.
        let step = link.handleIncoming(.linkTransfer(sequenceNumber: 1, payload: Data([0x42]), isOriginator: true))
        #expect(step.linkEstablished == true)
        #expect(link.state == .established)
        #expect(step.deliveredData == [Data([0x42])])
    }
}
