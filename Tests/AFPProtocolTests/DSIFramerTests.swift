// DSIFramerTests.swift
// AfterTalk Tests
//
// Tests for DSI frame accumulation and parsing

import Testing
import Foundation
@testable import AFPProtocol

@Suite("DSI Framer Tests")
struct DSIFramerTests {

    /// Helper to build a valid DSI packet
    func buildPacket(
        flags: UInt8 = 0x00,
        command: DSICommand = .command,
        requestID: UInt16 = 1,
        errorCode: UInt32 = 0,
        payload: Data = Data()
    ) -> Data {
        var packet = Data()
        packet.append(flags)
        packet.append(command.rawValue)
        packet.append(UInt8((requestID >> 8) & 0xFF))
        packet.append(UInt8(requestID & 0xFF))
        packet.append(UInt8((errorCode >> 24) & 0xFF))
        packet.append(UInt8((errorCode >> 16) & 0xFF))
        packet.append(UInt8((errorCode >> 8) & 0xFF))
        packet.append(UInt8(errorCode & 0xFF))
        let length = UInt32(payload.count)
        packet.append(UInt8((length >> 24) & 0xFF))
        packet.append(UInt8((length >> 16) & 0xFF))
        packet.append(UInt8((length >> 8) & 0xFF))
        packet.append(UInt8(length & 0xFF))
        packet.append(contentsOf: [0, 0, 0, 0])  // Reserved
        packet.append(payload)
        return packet
    }

    // MARK: - Basic Tests

    @Test("New framer has zero pending bytes")
    func newFramerEmpty() {
        let framer = DSIFramer()
        #expect(framer.pendingBytes == 0)
    }

    @Test("Feed single complete packet returns one packet")
    func feedCompletePacket() throws {
        var framer = DSIFramer()
        let packet = buildPacket(requestID: 42, payload: Data([0x01, 0x02, 0x03]))

        let packets = try framer.feed(packet)

        #expect(packets.count == 1)
        #expect(packets[0].header.requestID == 42)
        #expect(packets[0].payload == Data([0x01, 0x02, 0x03]))
        #expect(framer.pendingBytes == 0)
    }

    @Test("Feed multiple complete packets returns all packets")
    func feedMultiplePackets() throws {
        var framer = DSIFramer()

        let packet1 = buildPacket(requestID: 1)
        let packet2 = buildPacket(requestID: 2)
        let packet3 = buildPacket(requestID: 3)

        var combined = Data()
        combined.append(packet1)
        combined.append(packet2)
        combined.append(packet3)

        let packets = try framer.feed(combined)

        #expect(packets.count == 3)
        #expect(packets[0].header.requestID == 1)
        #expect(packets[1].header.requestID == 2)
        #expect(packets[2].header.requestID == 3)
    }

    // MARK: - Partial Data Tests

    @Test("Partial header waits for more data")
    func partialHeader() throws {
        var framer = DSIFramer()

        // Only 10 bytes (header needs 16)
        let partial = Data(repeating: 0, count: 10)
        let packets = try framer.feed(partial)

        #expect(packets.isEmpty)
        #expect(framer.pendingBytes == 10)
    }

    @Test("Complete header but partial payload waits")
    func partialPayload() throws {
        var framer = DSIFramer()

        let packet = buildPacket(payload: Data(repeating: 0xAB, count: 100))
        // Only send header + 50 bytes of payload (need 100)
        let partial = Data(packet.prefix(16 + 50))

        let packets = try framer.feed(partial)

        #expect(packets.isEmpty)
        #expect(framer.pendingBytes == 66)
    }

    @Test("Split packet delivered after complete data received")
    func splitPacket() throws {
        var framer = DSIFramer()

        let fullPacket = buildPacket(requestID: 99, payload: Data([0xDE, 0xAD, 0xBE, 0xEF]))

        // Split in half
        let firstHalf = Data(fullPacket.prefix(10))
        let secondHalf = Data(fullPacket.suffix(fullPacket.count - 10))

        let packets1 = try framer.feed(firstHalf)
        #expect(packets1.isEmpty)

        let packets2 = try framer.feed(secondHalf)
        #expect(packets2.count == 1)
        #expect(packets2[0].header.requestID == 99)
        #expect(packets2[0].payload == Data([0xDE, 0xAD, 0xBE, 0xEF]))
    }

    @Test("Byte-by-byte feeding works")
    func byteByByte() throws {
        var framer = DSIFramer()
        let packet = buildPacket(requestID: 123)

        // Feed one byte at a time
        for (index, byte) in packet.enumerated() {
            let packets = try framer.feed(Data([byte]))

            if index < packet.count - 1 {
                #expect(packets.isEmpty)
            } else {
                #expect(packets.count == 1)
                #expect(packets[0].header.requestID == 123)
            }
        }
    }

    // MARK: - Command Type Tests

    @Test("Framer handles all command types")
    func allCommandTypes() throws {
        var framer = DSIFramer()

        let commands: [DSICommand] = [
            .closeSession, .command, .getStatus,
            .openSession, .tickle, .write, .attention
        ]

        for command in commands {
            framer.reset()
            let packet = buildPacket(command: command)
            let packets = try framer.feed(packet)

            #expect(packets.count == 1, "Should parse \(command) packet")
            #expect(packets[0].header.command == command)
        }
    }

    // MARK: - Header Fields Tests

    @Test("Framer preserves all header fields")
    func preservesHeaderFields() throws {
        var framer = DSIFramer()

        let packet = buildPacket(
            flags: 0x01,
            command: .command,
            requestID: 0x1234,
            errorCode: 0x56789ABC,
            payload: Data()
        )

        let packets = try framer.feed(packet)

        #expect(packets.count == 1)
        let header = packets[0].header
        #expect(header.flags == 0x01)
        #expect(header.command == .command)
        #expect(header.requestID == 0x1234)
        #expect(header.errorCode == 0x56789ABC)
        #expect(header.totalLength == 0)
    }

    // MARK: - Payload Tests

    @Test("Framer handles empty payload")
    func emptyPayload() throws {
        var framer = DSIFramer()
        let packet = buildPacket(payload: Data())

        let packets = try framer.feed(packet)

        #expect(packets.count == 1)
        #expect(packets[0].payload.isEmpty)
    }

    @Test("Framer handles large payload")
    func largePayload() throws {
        var framer = DSIFramer()
        let largeData = Data(repeating: 0xAB, count: 65536)
        let packet = buildPacket(payload: largeData)

        let packets = try framer.feed(packet)

        #expect(packets.count == 1)
        #expect(packets[0].payload == largeData)
    }

    // MARK: - Reset Tests

    @Test("Reset clears pending data")
    func resetClearsPendingData() throws {
        var framer = DSIFramer()

        // Feed partial data
        _ = try framer.feed(Data(repeating: 0, count: 10))
        #expect(framer.pendingBytes == 10)

        framer.reset()
        #expect(framer.pendingBytes == 0)
    }

    // MARK: - Error Cases

    @Test("Invalid command throws error")
    func invalidCommandThrows() throws {
        var framer = DSIFramer()

        // Build packet with invalid command byte (0xFF)
        var invalidPacket = Data()
        invalidPacket.append(0x00)  // flags
        invalidPacket.append(0xFF)  // invalid command
        invalidPacket.append(contentsOf: [0, 1])  // request ID
        invalidPacket.append(contentsOf: [0, 0, 0, 0])  // error code
        invalidPacket.append(contentsOf: [0, 0, 0, 0])  // length
        invalidPacket.append(contentsOf: [0, 0, 0, 0])  // reserved

        #expect(throws: DSIFramer.FramingError.self) {
            _ = try framer.feed(invalidPacket)
        }
    }
}
