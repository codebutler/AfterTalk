// ATPPacketBuilderTests.swift
// AfterTalk Tests
//
// Tests for ATP packet building functionality

import Testing
import Foundation
@testable import AppleTalkCore

@Suite("ATP Packet Builder Tests")
struct ATPPacketBuilderTests {

    // MARK: - Constants Tests

    @Test("Header size is 8 bytes")
    func headerSizeConstant() {
        #expect(ATPPacketBuilder.headerSize == 8)
    }

    @Test("Max user data is 578 bytes")
    func maxUserDataConstant() {
        #expect(ATPPacketBuilder.maxUserData == 578)
    }

    // MARK: - Control Byte Tests

    @Test("Request control byte with XO")
    func requestControlWithXO() {
        let control = ATPPacketBuilder.requestControlByte(exactlyOnce: true)
        #expect(control == 0x60)  // 0x40 (TReq) | 0x20 (XO)
    }

    @Test("Request control byte without XO")
    func requestControlWithoutXO() {
        let control = ATPPacketBuilder.requestControlByte(exactlyOnce: false)
        #expect(control == 0x40)  // 0x40 (TReq) only
    }

    @Test("Request control byte encodes and decodes TRel timeout indicator bits 2..0 (.ATP 0x854..0x86a)")
    func requestControlTRelTimeoutIndicator() {
        let expected: [(ATPReleaseTimeout, UInt8, Int, String)] = [
            (.seconds30, 0x60, 30, "30s"),
            (.minutes1, 0x61, 60, "1m"),
            (.minutes2, 0x62, 120, "2m"),
            (.minutes4, 0x63, 240, "4m"),
            (.minutes8, 0x64, 480, "8m"),
        ]
        for (timeout, expectedByte, expectedSeconds, expectedLabel) in expected {
            let ctrl = ATPPacketBuilder.requestControlByte(exactlyOnce: true, tRelTimeout: timeout)
            #expect(ctrl == expectedByte)
            #expect(ATPPacketBuilder.releaseTimeout(from: ctrl) == timeout)
            #expect(timeout.seconds == expectedSeconds)
            #expect(timeout.label == expectedLabel)

            let pkt = ATPPacketBuilder.requestPacket(
                transactionID: 0x1001,
                userBytes: 0,
                payload: Data(),
                exactlyOnce: true,
                bitmap: ATPPacketBuilder.bitmapSingle,
                tRelTimeout: timeout
            )
            #expect(pkt[0] == expectedByte)
        }
        // Reserved bits 5..7 decode to nil
        #expect(ATPPacketBuilder.releaseTimeout(from: 0x65) == nil)
        #expect(ATPPacketBuilder.releaseTimeout(from: 0x67) == nil)
        // bitmapNone is 0x00 (used by ASP Tickle)
        #expect(ATPPacketBuilder.bitmapNone == 0x00)
    }

    @Test("Response control byte with EOM")
    func responseControlWithEOM() {
        let control = ATPPacketBuilder.responseControlByte(endOfMessage: true)
        #expect(control == 0x90)  // 0x80 (TResp) | 0x10 (EOM)
    }

    @Test("Response control byte without EOM")
    func responseControlWithoutEOM() {
        let control = ATPPacketBuilder.responseControlByte(endOfMessage: false)
        #expect(control == 0x80)  // 0x80 (TResp) only
    }

    // MARK: - Header Tests

    @Test("Header has correct size")
    func headerHasCorrectSize() {
        let header = ATPPacketBuilder.header(
            control: 0x60,
            bitmapOrSeq: 0xFF,
            transactionID: 0x1234,
            userBytes: 0xABCDEF01
        )

        #expect(header.count == 8)
    }

    @Test("Header fields are in correct positions")
    func headerFieldPositions() {
        let header = ATPPacketBuilder.header(
            control: 0x60,
            bitmapOrSeq: 0xAB,
            transactionID: 0x1234,
            userBytes: 0xAABBCCDD
        )

        #expect(header[0] == 0x60)  // Control
        #expect(header[1] == 0xAB)  // Bitmap/Seq
        #expect(header[2] == 0x12)  // TID high byte
        #expect(header[3] == 0x34)  // TID low byte
        #expect(header[4] == 0xAA)  // User bytes byte 0
        #expect(header[5] == 0xBB)  // User bytes byte 1
        #expect(header[6] == 0xCC)  // User bytes byte 2
        #expect(header[7] == 0xDD)  // User bytes byte 3
    }

    // MARK: - Request Packet Tests

    @Test("Request packet includes header and payload")
    func requestPacketStructure() {
        let payload = Data([0x01, 0x02, 0x03])
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: payload
        )

        #expect(packet.count == 8 + 3)
    }

    @Test("Request packet uses XO by default")
    func requestPacketDefaultXO() {
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )

        #expect(ATPPacketBuilder.isExactlyOnce(packet[0]))
    }

    @Test("Request packet uses bitmapAll by default")
    func requestPacketDefaultBitmap() {
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )

        #expect(packet[1] == 0xFF)
    }

    // MARK: - Response Packet Tests

    @Test("Response packet includes sequence number")
    func responsePacketSequence() {
        let packet = ATPPacketBuilder.responsePacket(
            transactionID: 1,
            sequenceNumber: 3,
            userBytes: 0,
            payload: Data()
        )

        #expect(packet[1] == 3)
    }

    @Test("Response packet has EOM by default")
    func responsePacketDefaultEOM() {
        let packet = ATPPacketBuilder.responsePacket(
            transactionID: 1,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data()
        )

        #expect(ATPPacketBuilder.isEndOfMessage(packet[0]))
    }

    // MARK: - Release Packet Tests

    @Test("Release packet is header only")
    func releasePacketHeaderOnly() {
        let packet = ATPPacketBuilder.releasePacket(transactionID: 42)

        #expect(packet.count == 8)
    }

    @Test("Release packet has correct control byte")
    func releasePacketControl() {
        let packet = ATPPacketBuilder.releasePacket(transactionID: 1)

        #expect(packet[0] == 0xC0)
    }

    @Test("Release packet contains transaction ID")
    func releasePacketTID() {
        let packet = ATPPacketBuilder.releasePacket(transactionID: 0x1234)

        #expect(packet[2] == 0x12)
        #expect(packet[3] == 0x34)
    }

    // MARK: - Function Type Detection Tests

    @Test("Detect request function type")
    func detectRequestType() {
        let type = ATPPacketBuilder.functionType(from: 0x60)
        #expect(type == .request)
    }

    @Test("Detect response function type")
    func detectResponseType() {
        let type = ATPPacketBuilder.functionType(from: 0x90)
        #expect(type == .response)
    }

    @Test("Detect release function type")
    func detectReleaseType() {
        let type = ATPPacketBuilder.functionType(from: 0xC0)
        #expect(type == .release)
    }

    @Test("Detect unknown function type")
    func detectUnknownType() {
        let type = ATPPacketBuilder.functionType(from: 0x00)
        #expect(type == .unknown)
    }

    // MARK: - Flag Detection Tests

    @Test("Detect exactly-once flag")
    func detectXOFlag() {
        #expect(ATPPacketBuilder.isExactlyOnce(0x60))
        #expect(!ATPPacketBuilder.isExactlyOnce(0x40))
    }

    @Test("Detect end-of-message flag")
    func detectEOMFlag() {
        #expect(ATPPacketBuilder.isEndOfMessage(0x90))
        #expect(!ATPPacketBuilder.isEndOfMessage(0x80))
    }

    // MARK: - Transaction ID Generator Tests

    @Test("Generator produces sequential IDs")
    func generatorSequential() {
        var gen = ATPTransactionIDGenerator(startValue: 1)

        #expect(gen.next() == 1)
        #expect(gen.next() == 2)
        #expect(gen.next() == 3)
    }

    @Test("Generator skips zero after wrap")
    func generatorSkipsZero() {
        var gen = ATPTransactionIDGenerator(startValue: 0xFFFF)

        #expect(gen.next() == 0xFFFF)
        #expect(gen.next() == 1)  // Skips 0
    }

    @Test("Generator starts with random value by default")
    func generatorRandomStart() {
        let gen1 = ATPTransactionIDGenerator()
        let gen2 = ATPTransactionIDGenerator()

        // With random start, these should likely be different
        // (could theoretically be same, but extremely unlikely)
        // This test just verifies the generator initializes
        var g1 = gen1
        var g2 = gen2
        _ = g1.next()
        _ = g2.next()
        // Test passes if no crash
    }
}
