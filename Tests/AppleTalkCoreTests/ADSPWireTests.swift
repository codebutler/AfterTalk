// ADSPWireTests.swift
// AppleTalkCoreTests
//
// Wire encoding/decoding tests for ADSP (DDP type 7) per Inside AppleTalk Ch. 12,
// plus AppleTalkPacketDecoder ADSP dissection tests.

import Foundation
import Testing
@testable import AppleTalkCore

@Suite("ADSP Wire Codec & Packet Decoder")
struct ADSPWireTests {
    // MARK: - Header & Descriptor Layout (Inside AppleTalk Fig. 12-2)

    @Test func descriptorBitLayoutMatchesSpec() {
        // Bit 7 (0x80) = Control, Bit 6 (0x40) = AckReq, Bit 5 (0x20) = EOM, Bit 4 (0x10) = Attention
        #expect(ADSPDescriptor.data().rawValue == 0x00)
        #expect(ADSPDescriptor.data(eom: true).rawValue == 0x20)
        #expect(ADSPDescriptor.data(ackRequest: true).rawValue == 0x40)
        #expect(ADSPDescriptor.data(ackRequest: true, eom: true).rawValue == 0x60)

        #expect(ADSPDescriptor.attentionData.rawValue == 0x50)
        #expect(ADSPDescriptor.attentionAck.rawValue == 0x90)

        #expect(ADSPDescriptor.ack.rawValue == 0x80)
        #expect(ADSPDescriptor.probe.rawValue == 0xC0)
        #expect(ADSPDescriptor.control(.openRequest).rawValue == 0x81)
        #expect(ADSPDescriptor.control(.openAck).rawValue == 0x82)
        #expect(ADSPDescriptor.control(.openRequestAndAck).rawValue == 0x83)
        #expect(ADSPDescriptor.control(.openDenial).rawValue == 0x84)
        #expect(ADSPDescriptor.control(.closeAdvice).rawValue == 0x85)
        #expect(ADSPDescriptor.control(.forwardReset).rawValue == 0x86)
        #expect(ADSPDescriptor.control(.forwardResetAck).rawValue == 0x87)
        #expect(ADSPDescriptor.control(.retransmitAdvice).rawValue == 0x88)
    }

    @Test func encodeDecodeDataPacketsAndExactByteOffsets() throws {
        let payload = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])
        let packet = ADSPPacket.data(
            sourceConnID: 0x1234,
            firstByteSeq: 0x89ABCDEF,
            nextRecvSeq: 0x01234567,
            recvWindow: 0x4000,
            payload: payload,
            ackRequest: true,
            eom: true
        )
        let bytes = try ADSPWire.encode(packet)
        #expect(bytes.count == 13 + 5)

        // Verify exact big-endian byte layout per Fig. 12-2.
        #expect(Array(bytes) == [
            0x12, 0x34,             // srcConnID (0..1)
            0x89, 0xAB, 0xCD, 0xEF, // pktFirstByteSeq (2..5)
            0x01, 0x23, 0x45, 0x67, // pktNextRecvSeq (6..9)
            0x40, 0x00,             // pktRecvWdw (10..11)
            0x60,                   // descriptor: AckReq (0x40) | EOM (0x20) (12)
            0x48, 0x65, 0x6C, 0x6C, 0x6F,
        ])

        let decoded = try ADSPWire.decode(bytes)
        #expect(decoded == packet)

        // Zero-length EOM-only data packet (explicitly valid per p. 12-9).
        let eomOnly = ADSPPacket.data(
            sourceConnID: 7,
            firstByteSeq: 100,
            nextRecvSeq: 50,
            recvWindow: 8192,
            payload: Data(),
            ackRequest: false,
            eom: true
        )
        let eomBytes = try ADSPWire.encode(eomOnly)
        #expect(eomBytes.count == 13)
        #expect(eomBytes[12] == 0x20)
        #expect(try ADSPWire.decode(eomBytes) == eomOnly)

        // Max-size data packet (572 bytes payload -> 585 bytes total).
        let maxData = ADSPPacket.data(
            sourceConnID: 1,
            firstByteSeq: 0,
            nextRecvSeq: 0,
            recvWindow: 0xFFFF,
            payload: Data(repeating: 0xA5, count: ADSPConstants.maxDataPayloadSize)
        )
        let maxBytes = try ADSPWire.encode(maxData)
        #expect(maxBytes.count == 585)
        #expect(try ADSPWire.decode(maxBytes) == maxData)
    }

    @Test func encodeDecodeAllOpenControlPackets() throws {
        let openCodes: [ADSPControlCode] = [
            .openRequest,
            .openAck,
            .openRequestAndAck,
            .openDenial,
        ]

        for code in openCodes {
            let params = ADSPOpenParameters(
                version: ADSPConstants.protocolVersion,
                destinationConnID: code == .openRequest ? 0 : 0x5678,
                attnRecvSeq: 0xDEADBEEF
            )
            let pkt = ADSPPacket.open(
                code: code,
                sourceConnID: code == .openDenial ? 0 : 0x1122,
                firstByteSeq: 0x00000010,
                nextRecvSeq: 0x00000020,
                recvWindow: 0x2000,
                parameters: params
            )
            let encoded = try ADSPWire.encode(pkt)
            #expect(encoded.count == ADSPConstants.openPacketSize) // 21 bytes

            // Check 8-byte open parameter payload order per Fig. 12-11:
            // version (13..14), dstConnID (15..16), attnRecvSeq (17..20).
            #expect(encoded[12] == (0x80 | code.rawValue))
            #expect(Array(encoded[13..<15]) == [0x01, 0x00])
            let expectedDst: [UInt8] = code == .openRequest ? [0x00, 0x00] : [0x56, 0x78]
            #expect(Array(encoded[15..<17]) == expectedDst)
            #expect(Array(encoded[17..<21]) == [0xDE, 0xAD, 0xBE, 0xEF])

            let decoded = try ADSPWire.decode(encoded)
            #expect(decoded == pkt)
        }
    }

    @Test func encodeDecodeAllNonOpenControlPackets() throws {
        let cases: [(ADSPControlCode, Bool, UInt8)] = [
            (.probeOrAck, false, 0x80),
            (.probeOrAck, true, 0xC0),
            (.closeAdvice, false, 0x85),
            (.forwardReset, false, 0x86),
            (.forwardResetAck, false, 0x87),
            (.retransmitAdvice, false, 0x88),
        ]

        for (code, ackReq, expectedDescriptor) in cases {
            let pkt = ADSPPacket.control(
                code,
                sourceConnID: 99,
                firstByteSeq: 1000,
                nextRecvSeq: 2000,
                recvWindow: 4096,
                ackRequest: ackReq
            )
            let encoded = try ADSPWire.encode(pkt)
            #expect(encoded.count == ADSPConstants.headerSize)
            #expect(encoded[12] == expectedDescriptor)
            #expect(try ADSPWire.decode(encoded) == pkt)
        }
    }

    @Test func encodeDecodeAttentionAndAttentionAck() throws {
        // Attention message with code 0x0000 and empty data.
        let minAttn = ADSPPacket.attention(
            sourceConnID: 42,
            attnSendSeq: 0,
            attnRecvSeq: 0,
            message: ADSPAttentionMessage(code: 0x0000, data: Data())
        )
        let minEncoded = try ADSPWire.encode(minAttn)
        #expect(minEncoded.count == 15)
        #expect(minEncoded[10] == 0x00 && minEncoded[11] == 0x00) // PktAttnRecvWdw MUST be 0
        #expect(minEncoded[12] == 0x50)
        #expect(try ADSPWire.decode(minEncoded) == minAttn)

        // Attention message with max code 0xEFFF and max 570 bytes of data.
        let maxData = Data((0..<570).map { UInt8($0 & 0xFF) })
        let maxAttn = ADSPPacket.attention(
            sourceConnID: 0xBEEF,
            attnSendSeq: 0xFFFFFFFF,
            attnRecvSeq: 0x00000001,
            message: ADSPAttentionMessage(code: 0xEFFF, data: maxData)
        )
        let maxEncoded = try ADSPWire.encode(maxAttn)
        #expect(maxEncoded.count == 13 + 2 + 570)
        #expect(Array(maxEncoded[13..<15]) == [0xEF, 0xFF])
        #expect(try ADSPWire.decode(maxEncoded) == maxAttn)

        // Attention Ack (0x90) is header-only with PktAttnRecvWdw == 0.
        let attnAck = ADSPPacket.attentionAck(
            sourceConnID: 0xBEEF,
            attnSendSeq: 5,
            attnRecvSeq: 6
        )
        let ackEncoded = try ADSPWire.encode(attnAck)
        #expect(ackEncoded.count == 13)
        #expect(ackEncoded[10] == 0 && ackEncoded[11] == 0)
        #expect(ackEncoded[12] == 0x90)
        #expect(try ADSPWire.decode(ackEncoded) == attnAck)
    }

    @Test func decodeHandlesNonZeroStartIndexSlices() throws {
        let pkt = ADSPPacket.open(
            code: .openRequestAndAck,
            sourceConnID: 77,
            firstByteSeq: 1,
            nextRecvSeq: 2,
            recvWindow: 8192,
            parameters: ADSPOpenParameters(version: 0x0100, destinationConnID: 55, attnRecvSeq: 3)
        )
        let wire = try ADSPWire.encode(pkt)
        var padded = Data([0xAA, 0xBB, 0xCC, 0xDD])
        padded.append(wire)
        padded.append(contentsOf: [0xEE, 0xFF])

        let slice = padded[4..<(4 + wire.count)]
        #expect(slice.startIndex == 4)
        #expect(try ADSPWire.decode(slice) == pkt)
    }

    @Test func malformedAndBoundaryPacketsRejected() throws {
        // Truncated headers (0..12 bytes).
        for len in 0..<ADSPConstants.headerSize {
            #expect(throws: ADSPWireError.truncatedHeader(len)) {
                _ = try ADSPWire.decode(Data(repeating: 0, count: len))
            }
        }

        // Invalid descriptor combinations per Ch. 12 pp. 12-12 – 12-14.
        let invalidDescriptors: [UInt8] = [
            0x01, // Data with non-zero control code
            0x10, // Attention data without AckRequest
            0x30, // Attention + EOM
            0x51, // Attention data with non-zero control code
            0xA0, // Control + EOM
            0x91, // Attention Ack with non-zero control code
            0xD0, // Attention Ack with AckRequest set
            0x89, 0x8A, 0x8F, // Reserved control codes 9..15
        ]
        for rawDesc in invalidDescriptors {
            var bytes = Data(repeating: 0, count: 13)
            bytes[12] = rawDesc
            #expect(throws: ADSPWireError.invalidDescriptor(rawDesc)) {
                _ = try ADSPWire.decode(bytes)
            }
        }

        // Open packet with wrong payload length (7 or 9 bytes instead of 8).
        var shortOpen = Data(repeating: 0, count: 20)
        shortOpen[12] = 0x81
        #expect(throws: ADSPWireError.invalidPayloadLength(expected: "8", actual: 7)) {
            _ = try ADSPWire.decode(shortOpen)
        }
        var longOpen = Data(repeating: 0, count: 22)
        longOpen[12] = 0x83
        #expect(throws: ADSPWireError.invalidPayloadLength(expected: "8", actual: 9)) {
            _ = try ADSPWire.decode(longOpen)
        }

        // Non-open control packet / AttentionAck with stray payload bytes.
        var badProbe = Data(repeating: 0, count: 14)
        badProbe[12] = 0xC0
        #expect(throws: ADSPWireError.invalidPayloadLength(expected: "0", actual: 1)) {
            _ = try ADSPWire.decode(badProbe)
        }
        var badAttnAck = Data(repeating: 0, count: 15)
        badAttnAck[12] = 0x90
        #expect(throws: ADSPWireError.invalidPayloadLength(expected: "0", actual: 2)) {
            _ = try ADSPWire.decode(badAttnAck)
        }

        // Data packet > 572 bytes.
        var oversizedData = Data(repeating: 0, count: 13 + 573)
        oversizedData[12] = 0x00
        #expect(throws: ADSPWireError.payloadTooLarge(573)) {
            _ = try ADSPWire.decode(oversizedData)
        }

        // Attention packet < 2 bytes (missing AttnCode) or > 572 bytes.
        var shortAttn = Data(repeating: 0, count: 14)
        shortAttn[12] = 0x50
        #expect(throws: ADSPWireError.invalidPayloadLength(expected: "2...572", actual: 1)) {
            _ = try ADSPWire.decode(shortAttn)
        }
        var oversizedAttn = Data(repeating: 0, count: 13 + 573)
        oversizedAttn[12] = 0x50
        #expect(throws: ADSPWireError.payloadTooLarge(573)) {
            _ = try ADSPWire.decode(oversizedAttn)
        }

        // Encode guards: reserved attention code (0xF000..0xFFFF) and > 570 bytes attention data.
        #expect(throws: ADSPWireError.reservedAttentionCode(0xF000)) {
            _ = try ADSPWire.encode(ADSPPacket.attention(
                sourceConnID: 1,
                attnSendSeq: 0,
                attnRecvSeq: 0,
                message: ADSPAttentionMessage(code: 0xF000)
            ))
        }
        #expect(throws: ADSPWireError.payloadTooLarge(571)) {
            _ = try ADSPWire.encode(ADSPPacket.attention(
                sourceConnID: 1,
                attnSendSeq: 0,
                attnRecvSeq: 0,
                message: ADSPAttentionMessage(code: 0x0001, data: Data(repeating: 0, count: 571))
            ))
        }
        #expect(throws: ADSPWireError.payloadTooLarge(573)) {
            _ = try ADSPWire.encode(ADSPPacket.data(
                sourceConnID: 1,
                firstByteSeq: 0,
                nextRecvSeq: 0,
                recvWindow: 100,
                payload: Data(repeating: 0, count: 573)
            ))
        }
    }

    // MARK: - AppleTalkPacketDecoder Integration

    @Test func packetDecoderDissectsAllADSPPacketTypes() throws {
        func decode(_ packet: ADSPPacket) throws -> DecodedAppleTalkPacket {
            let wire = try ADSPWire.encode(packet)
            let dg = AppleTalkDatagram(
                sourceNet: 100, sourceNode: 10, sourceSocket: 130,
                destinationNet: 100, destinationNode: 20, destinationSocket: 140,
                protocolType: DDPConstants.protocolADSP,
                payload: wire
            )
            return AppleTalkPacketDecoder.decodeDatagram(dg)
        }

        let openReq = try decode(ADSPPacket.open(
            code: .openRequest,
            sourceConnID: 42,
            firstByteSeq: 0,
            nextRecvSeq: 0,
            recvWindow: 8192,
            parameters: ADSPOpenParameters(version: 0x0100, destinationConnID: 0, attnRecvSeq: 0)
        ))
        #expect(openReq.protocolKind == .adsp)
        #expect(openReq.summary.contains("OpenReq"))
        #expect(openReq.summary.contains("CID=42"))
        #expect(openReq.summary.contains("v0x0100"))
        #expect(openReq.details.contains(where: { $0.field == "Destination ConnID" && $0.value == "0" }))

        let dataPkt = try decode(ADSPPacket.data(
            sourceConnID: 42,
            firstByteSeq: 128,
            nextRecvSeq: 64,
            recvWindow: 4096,
            payload: Data("Hello".utf8),
            ackRequest: true,
            eom: true
        ))
        #expect(dataPkt.protocolKind == .adsp)
        #expect(dataPkt.summary.contains("ADSP Data"))
        #expect(dataPkt.summary.contains("seq=128"))
        #expect(dataPkt.summary.contains("ack=64"))
        #expect(dataPkt.summary.contains("EOM"))
        #expect(dataPkt.summary.contains("AckReq"))

        let probe = try decode(ADSPPacket.control(
            .probeOrAck, sourceConnID: 42, firstByteSeq: 10, nextRecvSeq: 20, recvWindow: 8192, ackRequest: true
        ))
        #expect(probe.summary.contains("ADSP Probe"))

        let ack = try decode(ADSPPacket.control(
            .probeOrAck, sourceConnID: 42, firstByteSeq: 10, nextRecvSeq: 20, recvWindow: 8192, ackRequest: false
        ))
        #expect(ack.summary.contains("ADSP Ack"))

        let fwdReset = try decode(ADSPPacket.control(
            .forwardReset, sourceConnID: 42, firstByteSeq: 500, nextRecvSeq: 20, recvWindow: 8192
        ))
        #expect(fwdReset.summary.contains("ForwardReset"))

        let attn = try decode(ADSPPacket.attention(
            sourceConnID: 42,
            attnSendSeq: 7,
            attnRecvSeq: 3,
            message: ADSPAttentionMessage(code: 0x1234, data: Data([1, 2, 3]))
        ))
        #expect(attn.summary.contains("ADSP Attention"))
        #expect(attn.summary.contains("0x1234"))
        #expect(attn.details.contains(where: { $0.field == "Attention Code" && $0.value == "0x1234" }))

        let attnAck = try decode(ADSPPacket.attentionAck(sourceConnID: 99, attnSendSeq: 3, attnRecvSeq: 8))
        #expect(attnAck.summary.contains("ADSP AttentionAck"))
        #expect(attnAck.summary.contains("aack=8"))

        // Malformed ADSP packet decodes safely without crashing.
        let malformedDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 10, sourceSocket: 130,
            destinationNet: 100, destinationNode: 20, destinationSocket: 140,
            protocolType: DDPConstants.protocolADSP,
            payload: Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x8F])
        )
        let malformed = AppleTalkPacketDecoder.decodeDatagram(malformedDg)
        #expect(malformed.protocolKind == .adsp)
        #expect(malformed.summary.contains("Malformed"))
    }

    @Test("Attention (0x50) and AttentionAck (0x90) reject non-zero PktAttnRecvWdw (.DSP FUN_0000185a / OTLib$adsp FUN_10002c4c)")
    func attentionRejectsNonZeroRecvWindowOnDecode() throws {
        // Build valid Attention Data (0x50), then mutate bytes 10..11 (PktAttnRecvWdw) to non-zero 0x0001.
        var attnBytes = try ADSPWire.encode(ADSPPacket.attention(
            sourceConnID: 42,
            attnSendSeq: 1,
            attnRecvSeq: 0,
            message: ADSPAttentionMessage(code: 0x0100, data: Data([0xAA]))
        ))
        attnBytes[10] = 0x00
        attnBytes[11] = 0x01
        #expect(throws: ADSPWireError.nonZeroAttentionRecvWindow(0x0001)) {
            _ = try ADSPWire.decode(attnBytes)
        }

        // Build valid Attention Ack (0x90), then mutate bytes 10..11 to non-zero 0x1000.
        var ackBytes = try ADSPWire.encode(ADSPPacket.attentionAck(
            sourceConnID: 42,
            attnSendSeq: 1,
            attnRecvSeq: 2
        ))
        ackBytes[10] = 0x10
        ackBytes[11] = 0x00
        #expect(throws: ADSPWireError.nonZeroAttentionRecvWindow(0x1000)) {
            _ = try ADSPWire.decode(ackBytes)
        }
    }
}
