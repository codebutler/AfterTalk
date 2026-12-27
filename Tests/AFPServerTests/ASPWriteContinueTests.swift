// ASPWriteContinueTests.swift
// The server side of an FPWrite's WriteContinue: one request for as many
// response packets as the buffer needs, gathered by ATP sequence number.

import Testing
import Foundation
import AFPProtocol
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
        _ = response.receive(sequence: 2, data: Data([5, 6]), isEOM: false)
        _ = response.receive(sequence: 0, data: Data([1, 2]), isEOM: false)
        #expect(!response.isComplete)
        #expect(response.missing == 0x02)
        // Every packet asked for: complete without EOM.
        #expect(response.receive(sequence: 1, data: Data([3, 4]), isEOM: false) == .complete)
        #expect(response.isComplete)
        #expect(response.data == Data([1, 2, 3, 4, 5, 6]))
    }

    @Test("End-of-message ends the response before the last packet asked for")
    func testEndOfMessage() {
        var response = Response(wanted: 0xFF)
        _ = response.receive(sequence: 0, data: Data([1]), isEOM: false)
        _ = response.receive(sequence: 1, data: Data([2]), isEOM: true)
        #expect(response.isComplete)
        #expect(response.missing == 0)
        #expect(response.data == Data([1, 2]))
    }

    @Test("A lost packet is the only one asked for again")
    func testMissing() {
        var response = Response(wanted: 0xFF)
        for seq in UInt8(0)..<8 where seq != 5 { _ = response.receive(sequence: seq, data: Data([seq]), isEOM: false) }
        #expect(!response.isComplete)
        #expect(response.missing == 0x20)
        // A duplicate, or a packet not asked for, changes nothing.
        #expect(response.receive(sequence: 3, data: Data([0xEE]), isEOM: false) == .ignored)
        #expect(response.receive(sequence: 5, data: Data([5]), isEOM: false) == .complete)
        #expect(response.data == Data(0..<8))
    }
}
