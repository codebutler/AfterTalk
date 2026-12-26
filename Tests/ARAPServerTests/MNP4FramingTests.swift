// MNP4FramingTests.swift
// ARAPServerTests
//
// Unit tests for MNP4 async framing (SYN DLE STX / DLE DLE / DLE ETX / CRC-16-IBM),
// LPDU codecs (LR, LD, LT, LA, LN, LNA), and the MNP4 reliable link state machine.

import Foundation
import Testing
@testable import ARAPServer

@Suite("MNP4 Framing & Reliable Link Tests")
struct MNP4FramingTests {

    @Test("Async framer round-trips payloads containing DLE, SYN, STX, and ETX byte-by-byte")
    func byteByByteEscapingAndFraming() {
        // Payload deliberately packed with every control delimiter (0x16, 0x10, 0x02, 0x03).
        let payload = Data([
            0x04, 0x04, 0x01, 0x01, 0x01,
            MNP4Constants.dle, MNP4Constants.dle, MNP4Constants.stx,
            MNP4Constants.etx, MNP4Constants.syn, 0x10, 0x03, 0x10, 0x02, 0xFF, 0x00,
        ])
        let wire = MNP4AsyncFramer.encodeFrame(payload)

        // Verify exact start delimiter SYN DLE STX
        #expect(wire.prefix(3) == Data([MNP4Constants.syn, MNP4Constants.dle, MNP4Constants.stx]))

        // Prepend random line noise before SYN DLE STX and deliver 1 byte at a time.
        var noisyWire = Data([0xAA, 0x55, 0x16, 0x99, 0x00])
        noisyWire.append(wire)

        var framer = MNP4AsyncFramer()
        var decoded: [MNP4FramerEvent] = []
        for byte in noisyWire {
            decoded.append(contentsOf: framer.feed([byte]))
        }

        #expect(decoded == [.frame(payload)])
    }

    @Test("CRC-16-IBM mismatch is detected and framer recovers cleanly on next valid frame")
    func crcMismatchDetectionAndRecovery() {
        let lpdu1 = Data([0x04, 0x04, 0x01, 0x01, 0x01, 0x41, 0x42, 0x43])
        let lpdu2 = Data([0x04, 0x04, 0x01, 0x01, 0x02, 0x58, 0x59, 0x5A])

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

    @Test("LPDU encode/decode round-trips LR, LD, LT (standard & optimized), LA, LN, and LNA")
    func lpduCodecRoundTrip() throws {
        let params = MNP4LinkParameters(
            framingMode: MNP4Constants.framingModeOctetOriented,
            windowSize: 8,
            maxInfoLength: 256,
            optimizationFlags: MNP4Constants.optimizationMaxInfo256 | MNP4Constants.optimizationFixedHeaders
        )
        let lr = MNP4LPDU.linkRequest(params)
        #expect(try MNP4LPDU.decode(lr.encode()) == lr)

        let ld = MNP4LPDU.linkDisconnect(reason: MNP4DisconnectReason.userInitiated.rawValue, userCode: 0x07)
        #expect(try MNP4LPDU.decode(ld.encode()) == ld)

        let ltPayload = Data("Hello Classic Mac".utf8)
        let lt = MNP4LPDU.linkTransfer(sequenceNumber: 42, payload: ltPayload)
        #expect(try MNP4LPDU.decode(lt.encode(optimizedHeaders: false)) == lt)
        #expect(try MNP4LPDU.decode(lt.encode(optimizedHeaders: true)) == lt)

        let la = MNP4LPDU.linkAcknowledgement(receiveSequence: 42, receiveCredit: 8)
        #expect(try MNP4LPDU.decode(la.encode(optimizedHeaders: false)) == la)
        #expect(try MNP4LPDU.decode(la.encode(optimizedHeaders: true)) == la)

        let ln = MNP4LPDU.linkAttention(sequenceNumber: 3, attentionType: 1)
        #expect(try MNP4LPDU.decode(ln.encode()) == ln)

        let lna = MNP4LPDU.linkAttentionAck(sequenceNumber: 3)
        #expect(try MNP4LPDU.decode(lna.encode()) == lna)
    }

    @Test("MNP4LinkStateMachine negotiates LR, segments outbound LT, tracks mod-256 LA, and handles LD")
    func linkStateMachineLifecycle() throws {
        var link = MNP4LinkStateMachine(localParameters: .arapDefault)
        #expect(link.state == .waitLR)

        // Client proposes smaller window k=4 and maxInfo=64 with standard headers (opt=0)
        let clientParams = MNP4LinkParameters(
            framingMode: MNP4Constants.framingModeOctetOriented,
            windowSize: 4,
            maxInfoLength: 64,
            optimizationFlags: 0
        )
        let step1 = link.handleIncoming(.linkRequest(clientParams))
        #expect(step1.linkEstablished == true)
        #expect(link.state == .established)
        #expect(link.negotiatedParameters.windowSize == 4)
        #expect(link.negotiatedParameters.maxInfoLength == 64)
        #expect(link.negotiatedParameters.usesOptimizedHeaders == false)
        #expect(step1.framesToSend.count == 1)

        // Deliver an in-order LT(seq=1) -> expects LA(N(R)=1, N(k)=4)
        let step2 = link.handleIncoming(.linkTransfer(sequenceNumber: 1, payload: Data([1, 2, 3])))
        #expect(step2.deliveredData == [Data([1, 2, 3])])
        #expect(step2.framesToSend.count == 1)
        var framer = MNP4AsyncFramer()
        let laEvents = framer.feed(step2.framesToSend[0])
        guard case .frame(let rawLA) = laEvents.first else {
            Issue.record("Expected framed LA")
            return
        }
        #expect(try MNP4LPDU.decode(rawLA) == .linkAcknowledgement(receiveSequence: 1, receiveCredit: 4))

        // Outbound 150 bytes must segment into 3 LT frames (64 + 64 + 22)
        let outboundFrames = link.enqueueUserData(Data(repeating: 0xAB, count: 150))
        #expect(outboundFrames.count == 3)
        #expect(link.unacknowledgedCount == 3)
        #expect(link.retransmitUnackedFrames().count == 3)

        // Cumulative LA(N(R)=2) retires seq 1 & 2, leaving seq 3 unacked
        _ = link.handleIncoming(.linkAcknowledgement(receiveSequence: 2, receiveCredit: 4))
        #expect(link.unacknowledgedCount == 1)

        // LA(N(R)=3) retires the final frame
        _ = link.handleIncoming(.linkAcknowledgement(receiveSequence: 3, receiveCredit: 4))
        #expect(link.unacknowledgedCount == 0)

        // Disconnect via LD
        let stepLD = link.handleIncoming(.linkDisconnect(reason: MNP4DisconnectReason.userInitiated.rawValue, userCode: nil))
        #expect(stepLD.disconnectedReason == MNP4DisconnectReason.userInitiated.rawValue)
        #expect(link.state == .disconnected)
    }
}
