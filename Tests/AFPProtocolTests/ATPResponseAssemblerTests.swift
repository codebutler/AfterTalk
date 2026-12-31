// ATPResponseAssemblerTests.swift
// AfterTalk Tests
//
// Tests for ATP response assembly functionality

import Testing
import Foundation
@testable import AFPProtocol
import AppleTalkCore

@Suite("ATP Response Assembler Tests")
struct ATPResponseAssemblerTests {

    // MARK: - Completion (Inside AppleTalk 9-10, 9-17, 9-23)

    @Test("A request for one packet: the single reply completes without EOM")
    func singleRequestedPacketWithoutEOM() {
        var assembler = ATPResponseAssembler(requestBitmap: 0x01)
        #expect(assembler.receive(sequence: 0, userBytes: 0xFB01_0000, data: Data(), isEOM: false) == .complete)
        #expect(assembler.isComplete)
        #expect(assembler.userBytes == 0xFB01_0000)
        #expect(assembler.payload == Data())
    }

    @Test("A recorded System 7.5 OpenSessReply (80 00 17 CE FB 01 00 00) completes an OpenSess sent with bitmap 0x01")
    func recordedOpenSessReply() throws {
        let frame = Data([0x80, 0x00, 0x17, 0xCE, 0xFB, 0x01, 0x00, 0x00])
        let header = try #require(ATPHeader(data: frame))
        #expect(!ATPPacketBuilder.isEndOfMessage(header.control))
        var assembler = ATPResponseAssembler(requestBitmap: ATPPacketBuilder.bitmapSingle)
        #expect(assembler.receive(sequence: header.bitmapOrSeq, userBytes: header.userBytes, data: header.payload, isEOM: false) == .complete)
        let parsed = ASPResponseParser.parseOpenSessionResponse(try #require(assembler.userBytes))
        #expect(parsed.isSuccess)
        #expect(parsed.sss == 0xFB)
        #expect(parsed.sessionID == 1)
    }

    @Test("The same reply to a request for eight packets is not complete: more may follow")
    func singlePacketWithoutEOMAgainstFullBitmap() {
        var assembler = ATPResponseAssembler(requestBitmap: 0xFF)
        #expect(assembler.receive(sequence: 0, userBytes: 0, data: Data([1]), isEOM: false) == .pending)
        #expect(assembler.missingBitmap == 0xFE)
    }

    @Test("Single packet with EOM completes a request for eight")
    func singlePacketEOM() {
        var assembler = ATPResponseAssembler()
        let data = Data([0x01, 0x02, 0x03])
        #expect(assembler.addPacket(sequence: 0, data: data, isEOM: true) == data)
        #expect(assembler.isComplete)
        #expect(assembler.packetCount == 1)
    }

    @Test("Every requested packet arrived: complete without EOM")
    func allRequestedPacketsWithoutEOM() {
        var assembler = ATPResponseAssembler(requestBitmap: 0x07)
        #expect(assembler.receive(sequence: 0, userBytes: 7, data: Data([1]), isEOM: false) == .pending)
        #expect(assembler.receive(sequence: 2, userBytes: 0, data: Data([3]), isEOM: false) == .pending)
        #expect(assembler.receive(sequence: 1, userBytes: 0, data: Data([2]), isEOM: false) == .complete)
        #expect(assembler.payload == Data([1, 2, 3]))
        #expect(assembler.userBytes == 7)
    }

    @Test("Eight requested, eight received without EOM")
    func eightPacketsWithoutEOM() {
        var assembler = ATPResponseAssembler()
        for seq in UInt8(0)..<7 {
            #expect(assembler.receive(sequence: seq, userBytes: 0, data: Data([seq]), isEOM: false) == .pending)
        }
        #expect(assembler.receive(sequence: 7, userBytes: 0, data: Data([7]), isEOM: false) == .complete)
        #expect(assembler.payload == Data(0..<8))
    }

    @Test("EOM with fewer packets than requested completes")
    func eomWithFewerPackets() {
        var assembler = ATPResponseAssembler()
        #expect(assembler.receive(sequence: 0, userBytes: 0, data: Data([1, 2]), isEOM: false) == .pending)
        #expect(assembler.receive(sequence: 1, userBytes: 0, data: Data([3, 4]), isEOM: true) == .complete)
        #expect(assembler.payload == Data([1, 2, 3, 4]))
    }

    @Test("EOM before an earlier packet: complete once the earlier one arrives")
    func eomOutOfOrder() {
        var assembler = ATPResponseAssembler()
        #expect(assembler.receive(sequence: 1, userBytes: 0, data: Data([3, 4]), isEOM: true) == .pending)
        #expect(assembler.missingBitmap == 0x01)
        #expect(assembler.receive(sequence: 0, userBytes: 9, data: Data([1, 2]), isEOM: false) == .complete)
        #expect(assembler.payload == Data([1, 2, 3, 4]))
        // User bytes come from packet 0, whatever arrived first.
        #expect(assembler.userBytes == 9)
    }

    @Test("Missing middle packet: the retry asks for just that packet")
    func missingMiddlePacket() {
        var assembler = ATPResponseAssembler()
        _ = assembler.receive(sequence: 0, userBytes: 0, data: Data([0x01]), isEOM: false)
        _ = assembler.receive(sequence: 2, userBytes: 0, data: Data([0x03]), isEOM: true)
        #expect(!assembler.isComplete)
        #expect(assembler.missingSequences == [1])
        #expect(assembler.missingBitmap == 0x02)
        #expect(assembler.addPacket(sequence: 1, data: Data([0x02]), isEOM: false) == Data([0x01, 0x02, 0x03]))
    }

    @Test("Missing packets without EOM: the retry asks for every packet still wanted")
    func missingWithoutEOM() {
        var assembler = ATPResponseAssembler(requestBitmap: 0x0F)
        _ = assembler.receive(sequence: 0, userBytes: 0, data: Data(), isEOM: false)
        _ = assembler.receive(sequence: 3, userBytes: 0, data: Data(), isEOM: false)
        #expect(assembler.missingBitmap == 0x06)
    }

    @Test("Duplicates, packets not asked for and packets past EOM are ignored")
    func ignoredPackets() {
        var assembler = ATPResponseAssembler(requestBitmap: 0x03)
        #expect(assembler.receive(sequence: 0, userBytes: 1, data: Data([1]), isEOM: false) == .pending)
        #expect(assembler.receive(sequence: 0, userBytes: 2, data: Data([9]), isEOM: false) == .ignored)
        #expect(assembler.receive(sequence: 5, userBytes: 0, data: Data([5]), isEOM: false) == .ignored)
        #expect(assembler.receive(sequence: 200, userBytes: 0, data: Data(count: 578), isEOM: true) == .ignored)
        #expect(assembler.receive(sequence: 1, userBytes: 0, data: Data([2]), isEOM: false) == .complete)
        #expect(assembler.payload == Data([1, 2]))
        #expect(assembler.userBytes == 1)

        var eom = ATPResponseAssembler()
        _ = eom.receive(sequence: 1, userBytes: 0, data: Data([2]), isEOM: true)
        #expect(eom.receive(sequence: 4, userBytes: 0, data: Data([5]), isEOM: false) == .ignored)
        #expect(eom.receive(sequence: 0, userBytes: 0, data: Data([1]), isEOM: false) == .complete)
        #expect(eom.payload == Data([1, 2]))
    }

    @Test("Missing bitmap all present")
    func missingBitmapAllPresent() {
        var assembler = ATPResponseAssembler()
        _ = assembler.addPacket(sequence: 0, data: Data(), isEOM: true)
        #expect(assembler.missingBitmap == 0)
    }

    // MARK: - Reset Tests

    @Test("Reset wants the whole response again")
    func resetClearsState() {
        var assembler = ATPResponseAssembler(requestBitmap: 0x03)
        _ = assembler.addPacket(sequence: 0, data: Data([0x01]), isEOM: true)
        assembler.reset()
        #expect(!assembler.isComplete)
        #expect(assembler.packetCount == 0)
        #expect(assembler.missingBitmap == 0x03)
        #expect(assembler.userBytes == nil)
    }
}

@Suite("WriteContinue Packet Matcher Tests")
struct WriteContinuePacketMatcherTests {

    @Test("Match WriteContinue packet")
    func matchWriteContinue() {
        let userBytes = ASPPacketBuilder.commandUserBytes(
            function: .writeContinue,
            sessionID: 0x12,
            sequence: 0x0005
        )

        #expect(WriteContinuePacketMatcher.matches(
            userBytes: userBytes,
            expectedSessionID: 0x12,
            expectedSequence: 0x0005
        ))
    }

    @Test("Reject non-WriteContinue packet")
    func rejectNonWriteContinue() {
        let userBytes = ASPPacketBuilder.commandUserBytes(
            function: .command,
            sessionID: 0x12,
            sequence: 0x0005
        )

        #expect(!WriteContinuePacketMatcher.matches(
            userBytes: userBytes,
            expectedSessionID: 0x12,
            expectedSequence: 0x0005
        ))
    }

    @Test("Reject wrong session ID")
    func rejectWrongSession() {
        let userBytes = ASPPacketBuilder.commandUserBytes(
            function: .writeContinue,
            sessionID: 0x12,
            sequence: 0x0005
        )

        #expect(!WriteContinuePacketMatcher.matches(
            userBytes: userBytes,
            expectedSessionID: 0x99,  // Wrong session
            expectedSequence: 0x0005
        ))
    }

    @Test("Extract buffer size")
    func extractBufferSize() {
        let payload = Data([0x10, 0x00])  // 4096 bytes
        let size = WriteContinuePacketMatcher.extractBufferSize(payload)

        #expect(size == 4096)
    }

    @Test("Extract buffer size fails for short payload")
    func extractBufferSizeShort() {
        let payload = Data([0x10])  // Only 1 byte
        let size = WriteContinuePacketMatcher.extractBufferSize(payload)

        #expect(size == nil)
    }

    @Test("Parse WriteContinue request")
    func parseRequest() {
        let userBytes = ASPPacketBuilder.commandUserBytes(
            function: .writeContinue,
            sessionID: 0x42,
            sequence: 0x0003
        )
        let payload = Data([0x02, 0x00])  // 512 bytes

        let request = WriteContinuePacketMatcher.parseRequest(userBytes: userBytes, payload: payload)

        #expect(request?.sessionID == 0x42)
        #expect(request?.sequence == 0x0003)
        #expect(request?.bufferSize == 512)
    }
}
