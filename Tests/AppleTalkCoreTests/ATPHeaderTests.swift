import Foundation
import Testing

@testable import AppleTalkCore

@Suite("ATP header")
struct ATPHeaderTests {
    /// TReq with XO and a 2 minute release timer, bitmap for three packets.
    private static let packet = Data([0x62, 0x07, 0x12, 0x34, 0xA1, 0xB2, 0xC3, 0xD4, 0x55, 0x66])

    @Test("every field is read from its place, and encoding gives the same bytes")
    func fixture() throws {
        let header = try #require(ATPHeader(data: Self.packet))
        #expect(header.isRequest && header.isExactlyOnce)
        #expect(!header.isResponse && !header.isRelease)
        #expect(header.releaseTimeout == .minutes2)
        #expect(header.bitmapOrSeq == 0x07)
        #expect(header.transactionID == 0x1234)
        #expect(header.userBytes == 0xA1B2_C3D4)
        #expect((0..<4).map(header.userByte) == [0xA1, 0xB2, 0xC3, 0xD4])
        #expect(ATPHeader.userBytes(0xA1, 0xB2, 0xC3, 0xD4) == header.userBytes)
        #expect(header.payload == Data([0x55, 0x66]))
        #expect(header.encode() == Self.packet)
    }

    @Test("a slice that does not start at index 0 is read the same way")
    func slice() throws {
        let slice = (Data([0xFF, 0xFF, 0xFF]) + Self.packet).dropFirst(3)
        #expect(slice.startIndex == 3)
        let header = try #require(ATPHeader(data: slice))
        #expect(header == ATPHeader(data: Self.packet))
        #expect(header.payload.startIndex == 0)
    }

    @Test("fewer than 8 bytes is not a packet, 8 bytes is one without data")
    func shortInput() throws {
        for count in 0..<8 { #expect(ATPHeader(data: Self.packet.prefix(count)) == nil) }
        #expect(try #require(ATPHeader(data: Self.packet.prefix(8))).payload.isEmpty)
    }

    @Test("release timer codes, with the reserved ones as 30 seconds", arguments: [
        (0, 30), (1, 60), (2, 120), (3, 240), (4, 480), (5, 30), (6, 30), (7, 30),
    ])
    func releaseTimer(code: Int, seconds: Int) {
        let header = ATPHeader(control: 0x60 | UInt8(code), bitmapOrSeq: 1, transactionID: 1, userBytes: 0)
        #expect(header.releaseTimeout.seconds == seconds)
    }

    @Test("what the packet builder makes is read back")
    func builtPackets() throws {
        let response = try #require(ATPHeader(data: ATPPacketBuilder.responsePacket(
            transactionID: 9, sequenceNumber: 2, userBytes: 5, payload: Data([1]), endOfMessage: true
        )))
        #expect(response.isResponse && response.isEndOfMessage)
        #expect(response.bitmapOrSeq == 2)
        let release = try #require(ATPHeader(data: ATPPacketBuilder.releasePacket(transactionID: 9)))
        #expect(release.isRelease)
        #expect(release.transactionID == 9)
    }
}
