// ASPPacketBuilderTests.swift
// AfterTalk Tests
//
// Tests for ASP packet building functionality

import Testing
import Foundation
@testable import AFPProtocol

@Suite("ASP Packet Builder Tests")
struct ASPPacketBuilderTests {

    // MARK: - User Bytes Construction Tests

    @Test("Open session user bytes format")
    func openSessionUserBytes() {
        let userBytes = ASPPacketBuilder.openSessionUserBytes(wssSocket: 0xAB, version: 0x0100)

        // Format: function (1) | wss (1) | version (2)
        #expect(ASPPacketBuilder.functionCode(from: userBytes) == 4)  // openSession
        #expect(ASPPacketBuilder.wssSocket(from: userBytes) == 0xAB)
        #expect(UInt16(userBytes & 0xFFFF) == 0x0100)
    }

    @Test("Command user bytes format")
    func commandUserBytes() {
        let userBytes = ASPPacketBuilder.commandUserBytes(
            function: .command,
            sessionID: 0x12,
            sequence: 0x3456
        )

        #expect(ASPPacketBuilder.functionCode(from: userBytes) == 2)  // command
        #expect(ASPPacketBuilder.sessionID(from: userBytes) == 0x12)
        #expect(ASPPacketBuilder.sequenceNumber(from: userBytes) == 0x3456)
    }

    @Test("Get status user bytes format")
    func getStatusUserBytes() {
        let userBytes = ASPPacketBuilder.getStatusUserBytes()

        #expect(ASPPacketBuilder.functionCode(from: userBytes) == 3)  // getStatus
    }

    @Test("Tickle user bytes format")
    func tickleUserBytes() {
        let userBytes = ASPPacketBuilder.tickleUserBytes(sessionID: 0x42)

        #expect(ASPPacketBuilder.functionCode(from: userBytes) == 5)  // tickle
        #expect(ASPPacketBuilder.sessionID(from: userBytes) == 0x42)
    }

    @Test("Attention user bytes format")
    func attentionUserBytes() {
        let userBytes = ASPPacketBuilder.attentionUserBytes(sessionID: 0x11, attentionCode: 0x8000)

        #expect(ASPPacketBuilder.functionCode(from: userBytes) == 8)  // attention
        #expect(ASPPacketBuilder.sessionID(from: userBytes) == 0x11)
        #expect(ASPPacketBuilder.sequenceNumber(from: userBytes) == 0x8000)
    }

    // MARK: - Write Payload Tests

    @Test("Write payload has size prefix")
    func writePayloadSizePrefix() {
        let commandBlock = Data([0x01, 0x02, 0x03, 0x04])
        let payload = ASPPacketBuilder.writePayload(commandBlock: commandBlock)

        #expect(payload.count == 2 + 4)  // 2-byte size + command
        #expect(payload[0] == 0x00)  // Size high byte
        #expect(payload[1] == 0x04)  // Size low byte
    }

    @Test("Write payload with large command")
    func writePayloadLargeCommand() {
        let commandBlock = Data(repeating: 0xAB, count: 0x1234)
        let payload = ASPPacketBuilder.writePayload(commandBlock: commandBlock)

        #expect(payload[0] == 0x12)  // Size high byte
        #expect(payload[1] == 0x34)  // Size low byte
    }

    // MARK: - User Bytes Parsing Tests

    @Test("Parse function code from user bytes")
    func parseFunctionCode() {
        let userBytes: UInt32 = 0x04_AB_01_00
        #expect(ASPPacketBuilder.functionCode(from: userBytes) == 4)
    }

    @Test("Parse session ID from user bytes")
    func parseSessionID() {
        let userBytes: UInt32 = 0x02_FF_00_00
        #expect(ASPPacketBuilder.sessionID(from: userBytes) == 0xFF)
    }

    @Test("Parse sequence number from user bytes")
    func parseSequenceNumber() {
        let userBytes: UInt32 = 0x02_00_12_34
        #expect(ASPPacketBuilder.sequenceNumber(from: userBytes) == 0x1234)
    }

    // MARK: - Sequence Counter Tests

    @Test("Sequence counter starts at 0")
    func sequenceCounterStartsAtZero() {
        var counter = ASPSequenceCounter()
        #expect(counter.next() == 0)
    }

    @Test("Sequence counter increments")
    func sequenceCounterIncrements() {
        var counter = ASPSequenceCounter()
        _ = counter.next()  // 0
        #expect(counter.next() == 1)
        #expect(counter.next() == 2)
    }

    @Test("Sequence counter wraps and skips 0")
    func sequenceCounterWraps() {
        var counter = ASPSequenceCounter()
        _ = counter.next()  // 0

        // Manually advance to near wrap
        for _ in 0..<0xFFFE {
            _ = counter.next()
        }

        #expect(counter.next() == 0xFFFF)
        #expect(counter.next() == 1)  // Skips 0
    }

    @Test("Sequence counter reset")
    func sequenceCounterReset() {
        var counter = ASPSequenceCounter()
        _ = counter.next()  // 0
        _ = counter.next()  // 1

        counter.reset()
        #expect(counter.next() == 0)  // Back to start
    }

    // MARK: - Response Parser Tests

    @Test("Parse open session response success")
    func parseOpenSessionSuccess() {
        let userBytes: UInt32 = 0xAB_12_00_00  // SSS=0xAB, sessID=0x12, error=0
        let response = ASPResponseParser.parseOpenSessionResponse(userBytes)

        #expect(response.sss == 0xAB)
        #expect(response.sessionID == 0x12)
        #expect(response.error == 0)
        #expect(response.isSuccess)
    }

    @Test("Parse open session response error")
    func parseOpenSessionError() {
        let userBytes: UInt32 = 0x00_00_FF_FF  // error=0xFFFF
        let response = ASPResponseParser.parseOpenSessionResponse(userBytes)

        #expect(response.error == 0xFFFF)
        #expect(!response.isSuccess)
    }

    @Test("Parse command response")
    func parseCommandResponse() {
        // AFP error code -5018 (object not found)
        let errorCode: Int32 = -5018
        let userBytes = UInt32(bitPattern: errorCode)
        let result = ASPResponseParser.parseCommandResponse(userBytes)

        #expect(result == -5018)
    }
}
