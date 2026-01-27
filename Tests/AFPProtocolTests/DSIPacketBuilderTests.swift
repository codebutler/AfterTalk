// DSIPacketBuilderTests.swift
// AfterTalk Tests
//
// Tests for DSI packet building functionality

import Testing
import Foundation
@testable import AFPProtocol

@Suite("DSI Packet Builder Tests")
struct DSIPacketBuilderTests {

    // MARK: - Header Construction Tests

    @Test("Header has correct size")
    func headerSize() {
        let header = DSIPacketBuilder.header(
            flags: 0x00,
            command: .command,
            requestID: 1,
            errorOrOffset: 0,
            payloadLength: 0
        )

        #expect(header.count == 16, "DSI header must be exactly 16 bytes")
    }

    @Test("Request header has flags = 0x00")
    func requestHeaderFlags() {
        let header = DSIPacketBuilder.requestHeader(
            command: .command,
            requestID: 1,
            payloadLength: 100
        )

        #expect(header[0] == 0x00, "Request flag should be 0x00")
    }

    @Test("Reply header has flags = 0x01")
    func replyHeaderFlags() {
        let header = DSIPacketBuilder.replyHeader(
            command: .command,
            requestID: 1,
            errorCode: 0,
            payloadLength: 100
        )

        #expect(header[0] == 0x01, "Reply flag should be 0x01")
    }

    @Test("Header contains correct command byte")
    func headerCommandByte() {
        let commands: [(DSICommand, UInt8)] = [
            (.closeSession, 1),
            (.command, 2),
            (.getStatus, 3),
            (.openSession, 4),
            (.tickle, 5),
            (.write, 6),
            (.attention, 8)
        ]

        for (command, expected) in commands {
            let header = DSIPacketBuilder.requestHeader(
                command: command,
                requestID: 1,
                payloadLength: 0
            )
            #expect(header[1] == expected, "Command \(command) should have byte value \(expected)")
        }
    }

    @Test("Header contains request ID in big-endian")
    func headerRequestID() {
        let requestID: UInt16 = 0x1234
        let header = DSIPacketBuilder.requestHeader(
            command: .command,
            requestID: requestID,
            payloadLength: 0
        )

        // Request ID is at bytes 2-3 (big-endian)
        let parsedID = UInt16(header[2]) << 8 | UInt16(header[3])
        #expect(parsedID == requestID)
    }

    @Test("Header contains write offset in big-endian")
    func headerWriteOffset() {
        let writeOffset: UInt32 = 0x12345678
        let header = DSIPacketBuilder.requestHeader(
            command: .write,
            requestID: 1,
            writeOffset: writeOffset,
            payloadLength: 100
        )

        // Write offset is at bytes 4-7 (big-endian)
        let parsedOffset = UInt32(header[4]) << 24 | UInt32(header[5]) << 16 |
                          UInt32(header[6]) << 8 | UInt32(header[7])
        #expect(parsedOffset == writeOffset)
    }

    @Test("Header contains payload length in big-endian")
    func headerPayloadLength() {
        let payloadLength: UInt32 = 0xABCDEF01
        let header = DSIPacketBuilder.requestHeader(
            command: .command,
            requestID: 1,
            payloadLength: payloadLength
        )

        // Payload length is at bytes 8-11 (big-endian)
        let parsedLength = UInt32(header[8]) << 24 | UInt32(header[9]) << 16 |
                          UInt32(header[10]) << 8 | UInt32(header[11])
        #expect(parsedLength == payloadLength)
    }

    @Test("Header reserved bytes are zero")
    func headerReservedBytesZero() {
        let header = DSIPacketBuilder.requestHeader(
            command: .command,
            requestID: 1,
            payloadLength: 100
        )

        // Reserved bytes are at 12-15
        #expect(header[12] == 0)
        #expect(header[13] == 0)
        #expect(header[14] == 0)
        #expect(header[15] == 0)
    }

    // MARK: - OpenSession Options Tests

    @Test("OpenSession options has correct format")
    func openSessionOptionsFormat() {
        let options = DSIPacketBuilder.openSessionOptions(requestedQuantum: 1024)

        // Format: option type (1) + length (1) + value (4) = 6 bytes
        #expect(options.count == 6)
        #expect(options[0] == 0x01, "Option type should be 0x01 (Attention Quantum)")
        #expect(options[1] == 0x04, "Option length should be 4")
    }

    @Test("OpenSession options contains requested quantum in big-endian")
    func openSessionOptionsQuantum() {
        let quantum: UInt32 = 2048
        let options = DSIPacketBuilder.openSessionOptions(requestedQuantum: quantum)

        let parsedQuantum = UInt32(options[2]) << 24 | UInt32(options[3]) << 16 |
                           UInt32(options[4]) << 8 | UInt32(options[5])
        #expect(parsedQuantum == quantum)
    }

    // MARK: - Complete Packet Tests

    @Test("Command packet includes header and payload")
    func commandPacketStructure() {
        let payload = Data([0x01, 0x02, 0x03, 0x04])
        let packet = DSIPacketBuilder.commandPacket(
            requestID: 1,
            command: .command,
            payload: payload
        )

        #expect(packet.count == 16 + payload.count)
        #expect(packet[1] == DSICommand.command.rawValue)

        // Verify payload length in header
        let payloadLength = UInt32(packet[8]) << 24 | UInt32(packet[9]) << 16 |
                           UInt32(packet[10]) << 8 | UInt32(packet[11])
        #expect(payloadLength == UInt32(payload.count))

        // Verify payload content
        let extractedPayload = Data(packet[16...])
        #expect(extractedPayload == payload)
    }

    @Test("Tickle packet has no payload")
    func ticklePacketNoPpayload() {
        let packet = DSIPacketBuilder.ticklePacket(requestID: 42)

        #expect(packet.count == 16)
        #expect(packet[1] == DSICommand.tickle.rawValue)

        // Payload length should be 0
        let payloadLength = UInt32(packet[8]) << 24 | UInt32(packet[9]) << 16 |
                           UInt32(packet[10]) << 8 | UInt32(packet[11])
        #expect(payloadLength == 0)
    }

    @Test("CloseSession packet has no payload")
    func closeSessionPacketNoPayload() {
        let packet = DSIPacketBuilder.closeSessionPacket(requestID: 0)

        #expect(packet.count == 16)
        #expect(packet[1] == DSICommand.closeSession.rawValue)
    }

    @Test("GetStatus packet has no payload")
    func getStatusPacketNoPayload() {
        let packet = DSIPacketBuilder.getStatusPacket(requestID: 5)

        #expect(packet.count == 16)
        #expect(packet[1] == DSICommand.getStatus.rawValue)
    }

    @Test("OpenSession packet includes options")
    func openSessionPacketIncludesOptions() {
        let packet = DSIPacketBuilder.openSessionPacket(requestID: 1, requestedQuantum: 1024)

        #expect(packet.count == 16 + 6)  // Header + options
        #expect(packet[1] == DSICommand.openSession.rawValue)
    }

    @Test("Write packet includes command and data")
    func writePacketStructure() {
        let commandData = Data([0x21, 0x00, 0x00])  // FPWrite command start
        let writeData = Data(repeating: 0xFF, count: 100)

        let packet = DSIPacketBuilder.writePacket(
            requestID: 1,
            commandData: commandData,
            writeData: writeData
        )

        #expect(packet.count == 16 + commandData.count + writeData.count)
        #expect(packet[1] == DSICommand.write.rawValue)

        // Verify write offset in header (should be commandData length)
        let writeOffset = UInt32(packet[4]) << 24 | UInt32(packet[5]) << 16 |
                         UInt32(packet[6]) << 8 | UInt32(packet[7])
        #expect(writeOffset == UInt32(commandData.count))
    }
}
