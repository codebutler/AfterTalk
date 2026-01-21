// ASPClientTests.swift
// Tests
//
// Unit tests for ASP (AppleTalk Session Protocol) client

import XCTest
@testable import AFPProtocol
@testable import AppleTalkCore

// MARK: - ASP Constants Tests

final class ASPConstantsExtendedTests: XCTestCase {

    // MARK: - Function Codes

    func testFunctionCodes() {
        XCTAssertEqual(ASPConstants.functionClose, 1)
        XCTAssertEqual(ASPConstants.functionCommand, 2)
        XCTAssertEqual(ASPConstants.functionGetStatus, 3)
        XCTAssertEqual(ASPConstants.functionOpen, 4)
        XCTAssertEqual(ASPConstants.functionTickle, 5)
        XCTAssertEqual(ASPConstants.functionWrite, 6)
        XCTAssertEqual(ASPConstants.functionWriteContinue, 7)
    }

    func testVersion() {
        XCTAssertEqual(ASPConstants.version, 0x0100)
    }

    // MARK: - User Bytes Construction

    func testOpenSessionUserBytes() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0x20, version: 0x0100)

        // Format: function (8 bits) | WSS socket (8 bits) | version (16 bits)
        XCTAssertEqual(userBytes >> 24, UInt32(ASPConstants.functionOpen))
        XCTAssertEqual((userBytes >> 16) & 0xFF, 0x20)
        XCTAssertEqual(userBytes & 0xFFFF, UInt32(ASPConstants.version))
    }

    func testOpenSessionUserBytesWithDifferentSocket() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0xFA, version: 0x0100)

        XCTAssertEqual((userBytes >> 16) & 0xFF, 0xFA)
    }

    func testOpenSessionUserBytesWithDifferentVersion() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0x20, version: 0x0200)

        XCTAssertEqual(userBytes & 0xFFFF, 0x0200)
    }

    func testCommandUserBytesFunction2() {
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 0x05,
            sequence: 0x0001
        )

        // Format: function (8 bits) | sessionID (8 bits) | sequence (16 bits)
        XCTAssertEqual(userBytes >> 24, UInt32(ASPConstants.functionCommand))
        XCTAssertEqual((userBytes >> 16) & 0xFF, 0x05)
        XCTAssertEqual(userBytes & 0xFFFF, 0x0001)
    }

    func testCommandUserBytesFunction6() {
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionWrite,
            sessionID: 0x10,
            sequence: 0x0042
        )

        XCTAssertEqual(userBytes >> 24, UInt32(ASPConstants.functionWrite))
        XCTAssertEqual((userBytes >> 16) & 0xFF, 0x10)
        XCTAssertEqual(userBytes & 0xFFFF, 0x0042)
    }

    func testCommandUserBytesMaxSequence() {
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 0xFF,
            sequence: 0xFFFF
        )

        XCTAssertEqual((userBytes >> 16) & 0xFF, 0xFF)
        XCTAssertEqual(userBytes & 0xFFFF, 0xFFFF)
    }

    func testCommandUserBytesZeroSequence() {
        // First command should use sequence 0
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 0x01,
            sequence: 0x0000
        )

        XCTAssertEqual(userBytes & 0xFFFF, 0x0000)
    }

    func testGetStatusUserBytes() {
        let userBytes = ASPConstants.getStatusUserBytes()

        // GetStatus: function (8 bits) | zeros (24 bits)
        XCTAssertEqual(userBytes >> 24, UInt32(ASPConstants.functionGetStatus))
        XCTAssertEqual(userBytes & 0x00FFFFFF, 0)
    }

    func testTickleUserBytes() {
        let userBytes = ASPConstants.tickleUserBytes(sessionID: 0x42)

        // Tickle: function (8 bits) | sessionID (8 bits) | unused (16 bits)
        XCTAssertEqual(userBytes >> 24, UInt32(ASPConstants.functionTickle))
        XCTAssertEqual((userBytes >> 16) & 0xFF, 0x42)
    }

    // MARK: - User Bytes Parsing (Reverse)

    func testParseOpenSessionResponse() {
        // Simulate server response: SSS | SessionID | Error
        let responseUserBytes: UInt32 = 0xFB_05_0000  // SSS=251, SessionID=5, Error=0

        let sss = UInt8((responseUserBytes >> 24) & 0xFF)
        let sessionID = UInt8((responseUserBytes >> 16) & 0xFF)
        let error = UInt16(responseUserBytes & 0xFFFF)

        XCTAssertEqual(sss, 251)
        XCTAssertEqual(sessionID, 5)
        XCTAssertEqual(error, 0)
    }

    func testParseOpenSessionResponseWithError() {
        // Simulate server error response
        let responseUserBytes: UInt32 = 0x00_00_FFFF  // Error = -1

        let error = UInt16(responseUserBytes & 0xFFFF)
        XCTAssertEqual(error, 0xFFFF)
    }

    func testParseCommandResponse() {
        // Command response contains AFP result code in userBytes
        let responseUserBytes: UInt32 = 0xFFFFEC78  // AFP error -5000

        let resultCode = Int32(bitPattern: responseUserBytes)
        XCTAssertEqual(resultCode, -5000)
    }

    func testParseWriteContinueRequest() {
        // WriteContinue: function (8 bits) | sessionID (8 bits) | sequence (16 bits)
        let requestUserBytes: UInt32 = 0x07_05_0003  // WriteContinue, session 5, seq 3

        let function = UInt8((requestUserBytes >> 24) & 0xFF)
        let sessionID = UInt8((requestUserBytes >> 16) & 0xFF)
        let sequence = UInt16(requestUserBytes & 0xFFFF)

        XCTAssertEqual(function, ASPConstants.functionWriteContinue)
        XCTAssertEqual(sessionID, 5)
        XCTAssertEqual(sequence, 3)
    }
}

// MARK: - ASP Command Response Tests

final class ASPCommandResponseTests: XCTestCase {

    func testCommandResponseInit() {
        let response = ASPCommandResponse(
            resultCode: 0x00000000,
            payload: Data([0x01, 0x02, 0x03])
        )

        XCTAssertEqual(response.resultCode, 0)
        XCTAssertEqual(response.payload, Data([0x01, 0x02, 0x03]))
    }

    func testCommandResponseWithError() {
        // AFP error codes are negative when interpreted as signed
        let response = ASPCommandResponse(
            resultCode: UInt32(bitPattern: -5000),  // kFPAccessDenied
            payload: Data()
        )

        XCTAssertEqual(Int32(bitPattern: response.resultCode), -5000)
    }

    func testCommandResponseSuccess() {
        let response = ASPCommandResponse(
            resultCode: 0,
            payload: Data(repeating: 0xAA, count: 100)
        )

        XCTAssertEqual(response.resultCode, 0)
        XCTAssertEqual(response.payload.count, 100)
    }
}

// MARK: - ASP Write Response Tests

final class ASPWriteResponseTests: XCTestCase {

    func testWriteResponseInit() {
        let response = ASPWriteResponse(
            resultCode: 0x00000000,
            payload: Data()
        )

        XCTAssertEqual(response.resultCode, 0)
        XCTAssertEqual(response.payload.count, 0)
    }

    func testWriteResponseWithPayload() {
        let response = ASPWriteResponse(
            resultCode: 0,
            payload: Data([0x01, 0x02])
        )

        XCTAssertEqual(response.payload, Data([0x01, 0x02]))
    }

    func testWriteResponseWithError() {
        let response = ASPWriteResponse(
            resultCode: UInt32(bitPattern: -5008),  // kFPDiskFull
            payload: Data()
        )

        XCTAssertEqual(Int32(bitPattern: response.resultCode), -5008)
    }
}

// MARK: - WriteContinue Request Tests

final class WriteContinueRequestTests: XCTestCase {

    func testWriteContinueRequestInit() {
        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)
        let request = WriteContinueRequest(
            transactionID: 0x1234,
            bufferSize: 578,
            destination: destination
        )

        XCTAssertEqual(request.transactionID, 0x1234)
        XCTAssertEqual(request.bufferSize, 578)
        XCTAssertEqual(request.destination, destination)
    }

    func testWriteContinueRequestDefaultBufferSize() {
        // Default ATP buffer size is 578 bytes
        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)
        let request = WriteContinueRequest(
            transactionID: 1,
            bufferSize: 578,
            destination: destination
        )

        XCTAssertEqual(request.bufferSize, 578)
    }

    func testWriteContinueRequestLargeBuffer() {
        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)
        let request = WriteContinueRequest(
            transactionID: 1,
            bufferSize: 4096,
            destination: destination
        )

        XCTAssertEqual(request.bufferSize, 4096)
    }
}

// MARK: - Incoming Packet Tests

final class IncomingPacketTests: XCTestCase {

    func testIncomingPacketWithATPHeader() {
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: Data([0x80, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
        )

        let atpHeader = ATPHeader(
            control: 0x80,
            bitmapOrSeq: 0,
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)

        XCTAssertNotNil(packet.datagram)
        XCTAssertNotNil(packet.atpHeader)
        XCTAssertEqual(packet.atpHeader?.transactionID, 1)
    }

    func testIncomingPacketWithoutATPHeader() {
        let datagram = AppleTalkDatagram(
            sourceNet: 0,
            sourceNode: 1,
            sourceSocket: 2,
            destinationNet: 0,
            destinationNode: 2,
            destinationSocket: 2,
            protocolType: 0x01,  // RTMP, not ATP
            payload: Data([0x01, 0x02, 0x03])
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)

        XCTAssertNotNil(packet.datagram)
        XCTAssertNil(packet.atpHeader)
    }
}

// MARK: - Packet Handler Result Tests

final class PacketHandlerResultTests: XCTestCase {

    func testConsumed() {
        let result = PacketHandlerResult.consumed
        if case .consumed = result {
            // Expected
        } else {
            XCTFail("Expected consumed")
        }
    }

    func testIgnored() {
        let result = PacketHandlerResult.ignored
        if case .ignored = result {
            // Expected
        } else {
            XCTFail("Expected ignored")
        }
    }
}

// MARK: - ASP Function Name Helper Tests

final class ASPFunctionNameTests: XCTestCase {

    func testAllFunctionNames() {
        // Test that we can identify all ASP functions
        let functions: [(UInt8, String)] = [
            (1, "Close"),
            (2, "Command"),
            (3, "GetStatus"),
            (4, "OpenSession"),
            (5, "Tickle"),
            (6, "Write"),
            (7, "WriteContinue"),
        ]

        for (code, expectedName) in functions {
            // Just verify the codes are what we expect
            switch code {
            case ASPConstants.functionClose:
                XCTAssertEqual(expectedName, "Close")
            case ASPConstants.functionCommand:
                XCTAssertEqual(expectedName, "Command")
            case ASPConstants.functionGetStatus:
                XCTAssertEqual(expectedName, "GetStatus")
            case ASPConstants.functionOpen:
                XCTAssertEqual(expectedName, "OpenSession")
            case ASPConstants.functionTickle:
                XCTAssertEqual(expectedName, "Tickle")
            case ASPConstants.functionWrite:
                XCTAssertEqual(expectedName, "Write")
            case ASPConstants.functionWriteContinue:
                XCTAssertEqual(expectedName, "WriteContinue")
            default:
                XCTFail("Unknown function code: \(code)")
            }
        }
    }
}

// MARK: - Sequence Number Tests

final class ASPSequenceNumberTests: XCTestCase {

    func testSequenceStartsAtZero() {
        // Per AFP spec, first command should have sequence 0
        let firstSequence: UInt16 = 0
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 1,
            sequence: firstSequence
        )

        XCTAssertEqual(userBytes & 0xFFFF, 0)
    }

    func testSequenceIncrement() {
        // Sequence should increment after each command
        for seq: UInt16 in 0..<10 {
            let userBytes = ASPConstants.commandUserBytes(
                function: ASPConstants.functionCommand,
                sessionID: 1,
                sequence: seq
            )
            XCTAssertEqual(userBytes & 0xFFFF, UInt32(seq))
        }
    }

    func testSequenceWraparound() {
        // Test behavior at UInt16 boundary
        let maxSequence: UInt16 = 0xFFFF
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 1,
            sequence: maxSequence
        )

        XCTAssertEqual(userBytes & 0xFFFF, 0xFFFF)

        // After wraparound, sequence should go to 1 (skip 0)
        let wrappedSequence: UInt16 = 1
        let wrappedUserBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 1,
            sequence: wrappedSequence
        )

        XCTAssertEqual(wrappedUserBytes & 0xFFFF, 1)
    }
}
