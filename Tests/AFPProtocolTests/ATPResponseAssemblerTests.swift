// ATPResponseAssemblerTests.swift
// AfterTalk Tests
//
// Tests for ATP response assembly functionality

import Testing
import Foundation
@testable import AFPProtocol

@Suite("ATP Response Assembler Tests")
struct ATPResponseAssemblerTests {

    // MARK: - Single Packet Tests

    @Test("Single packet with EOM completes immediately")
    func singlePacketEOM() {
        var assembler = ATPResponseAssembler()
        let data = Data([0x01, 0x02, 0x03])

        let result = assembler.addPacket(sequence: 0, data: data, isEOM: true)

        #expect(result == data)
        #expect(assembler.isComplete)
        #expect(assembler.packetCount == 1)
    }

    @Test("Single packet without EOM waits for more")
    func singlePacketNoEOM() {
        var assembler = ATPResponseAssembler()
        let data = Data([0x01, 0x02, 0x03])

        let result = assembler.addPacket(sequence: 0, data: data, isEOM: false)

        #expect(result == nil)
        #expect(!assembler.isComplete)
    }

    // MARK: - Multi-Packet Tests

    @Test("Two packets assembled in order")
    func twoPacketsInOrder() {
        var assembler = ATPResponseAssembler()
        let data0 = Data([0x01, 0x02])
        let data1 = Data([0x03, 0x04])

        let result0 = assembler.addPacket(sequence: 0, data: data0, isEOM: false)
        let result1 = assembler.addPacket(sequence: 1, data: data1, isEOM: true)

        #expect(result0 == nil)
        #expect(result1 == Data([0x01, 0x02, 0x03, 0x04]))
    }

    @Test("Two packets assembled out of order")
    func twoPacketsOutOfOrder() {
        var assembler = ATPResponseAssembler()
        let data0 = Data([0x01, 0x02])
        let data1 = Data([0x03, 0x04])

        let result1 = assembler.addPacket(sequence: 1, data: data1, isEOM: true)
        let result0 = assembler.addPacket(sequence: 0, data: data0, isEOM: false)

        #expect(result1 == nil)  // Still waiting for packet 0
        #expect(result0 == Data([0x01, 0x02, 0x03, 0x04]))
    }

    @Test("Three packets with gap")
    func threePacketsWithGap() {
        var assembler = ATPResponseAssembler()

        _ = assembler.addPacket(sequence: 0, data: Data([0x01]), isEOM: false)
        _ = assembler.addPacket(sequence: 2, data: Data([0x03]), isEOM: true)

        #expect(!assembler.isComplete)
        #expect(assembler.missingSequences == [1])

        let result = assembler.addPacket(sequence: 1, data: Data([0x02]), isEOM: false)
        #expect(result == Data([0x01, 0x02, 0x03]))
    }

    // MARK: - Missing Bitmap Tests

    @Test("Missing bitmap with no EOM")
    func missingBitmapNoEOM() {
        var assembler = ATPResponseAssembler()
        _ = assembler.addPacket(sequence: 0, data: Data(), isEOM: false)

        // Without EOM, we don't know what's missing
        #expect(assembler.missingBitmap == 0xFF)
    }

    @Test("Missing bitmap with EOM")
    func missingBitmapWithEOM() {
        var assembler = ATPResponseAssembler()
        _ = assembler.addPacket(sequence: 0, data: Data(), isEOM: false)
        _ = assembler.addPacket(sequence: 2, data: Data(), isEOM: true)

        // Missing packet 1
        #expect(assembler.missingBitmap == 0x02)  // bit 1 set
    }

    @Test("Missing bitmap all present")
    func missingBitmapAllPresent() {
        var assembler = ATPResponseAssembler()
        _ = assembler.addPacket(sequence: 0, data: Data(), isEOM: true)

        #expect(assembler.missingBitmap == 0)
    }

    // MARK: - Reset Tests

    @Test("Reset clears state")
    func resetClearsState() {
        var assembler = ATPResponseAssembler()
        _ = assembler.addPacket(sequence: 0, data: Data([0x01]), isEOM: true)

        assembler.reset()

        #expect(!assembler.isComplete)
        #expect(assembler.packetCount == 0)
    }

    // MARK: - Single Packet Response Detection

    @Test("Detect single packet response")
    func detectSinglePacketResponse() {
        #expect(ATPResponseAssembler.isSinglePacketResponse(isEOM: true, payloadSize: 100))
        #expect(ATPResponseAssembler.isSinglePacketResponse(isEOM: true, payloadSize: 578))
        #expect(!ATPResponseAssembler.isSinglePacketResponse(isEOM: false, payloadSize: 100))
        #expect(!ATPResponseAssembler.isSinglePacketResponse(isEOM: true, payloadSize: 600))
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
