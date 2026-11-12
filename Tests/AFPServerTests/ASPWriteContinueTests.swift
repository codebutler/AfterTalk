// ASPWriteContinueTests.swift
// The server side of an FPWrite's WriteContinue: one request for as many
// response packets as the buffer needs, gathered by ATP sequence number.

import Testing
import Foundation
@testable import AFPServer

@Suite("ASP WriteContinue Tests")
struct ASPWriteContinueTests {
    typealias Response = ASPServerSessionImpl.WriteContinueResponse

    @Test("The request asks for enough packets for its buffer, at most eight")
    func testPacketBitmap() {
        #expect(ASPServer.packetBitmap(forBytes: 1) == 0x01)
        #expect(ASPServer.packetBitmap(forBytes: kATPMaxPayloadSize) == 0x01)
        #expect(ASPServer.packetBitmap(forBytes: kATPMaxPayloadSize + 1) == 0x03)
        #expect(ASPServer.packetBitmap(forBytes: 4608) == 0xFF)
        #expect(ASPServer.packetBitmap(forBytes: kATPMaxTransactionPayload) == 0xFF)
        #expect(ASPServer.packetBitmap(forBytes: 1 << 20) == 0xFF)
    }

    @Test("Packets arriving out of order are assembled by sequence number")
    func testAssemblesInOrder() {
        var response = Response(wanted: 0x07)
        response.packets[2] = Data([5, 6])
        response.packets[0] = Data([1, 2])
        #expect(!response.isComplete)
        #expect(response.missing == 0x02)
        response.packets[1] = Data([3, 4])
        #expect(response.isComplete)
        #expect(response.data == Data([1, 2, 3, 4, 5, 6]))
    }

    @Test("End-of-message ends the response before the last packet asked for")
    func testEndOfMessage() {
        var response = Response(wanted: 0xFF)
        response.packets[0] = Data([1])
        response.packets[1] = Data([2])
        response.endOfMessage = 1
        #expect(response.isComplete)
        #expect(response.missing == 0)
        #expect(response.data == Data([1, 2]))
    }

    @Test("A lost packet is the only one asked for again")
    func testMissing() {
        var response = Response(wanted: 0xFF)
        for seq in UInt8(0)..<8 where seq != 5 { response.packets[seq] = Data([seq]) }
        #expect(!response.isComplete)
        #expect(response.missing == 0x20)
    }
}
