// DSISessionTests.swift
// Tests
//
// Unit tests for DSI protocol types

import XCTest
@testable import AFPProtocol

final class DSISessionTests: XCTestCase {

    // MARK: - DSIHeader Parsing Tests

    func testDSIHeaderValidRequest() throws {
        // Valid 16-byte DSI header for a request
        let data = Data([
            0x00,                   // Flags: Request
            0x02,                   // Command: Command (2)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code / Write Offset: 0
            0x00, 0x00, 0x00, 0x10, // Total Length: 16
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)

        XCTAssertEqual(header.flags, 0x00)
        XCTAssertTrue(header.isRequest)
        XCTAssertFalse(header.isReply)
        XCTAssertEqual(header.command, .command)
        XCTAssertEqual(header.requestID, 1)
        XCTAssertEqual(header.errorCode, 0)
        XCTAssertEqual(header.totalLength, 16)
        XCTAssertEqual(header.reserved, 0)
    }

    func testDSIHeaderValidReply() throws {
        // Valid 16-byte DSI header for a reply
        let data = Data([
            0x01,                   // Flags: Reply
            0x02,                   // Command: Command (2)
            0x00, 0x05,             // Request ID: 5
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x01, 0x00, // Total Length: 256
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)

        XCTAssertEqual(header.flags, 0x01)
        XCTAssertFalse(header.isRequest)
        XCTAssertTrue(header.isReply)
        XCTAssertEqual(header.command, .command)
        XCTAssertEqual(header.requestID, 5)
        XCTAssertEqual(header.totalLength, 256)
    }

    func testDSIHeaderCloseSession() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x01,                   // Command: CloseSession (1)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        XCTAssertEqual(header.command, .closeSession)
    }

    func testDSIHeaderGetStatus() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x03,                   // Command: GetStatus (3)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        XCTAssertEqual(header.command, .getStatus)
    }

    func testDSIHeaderOpenSession() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x04,                   // Command: OpenSession (4)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x06, // Total Length: 6 (for options)
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        XCTAssertEqual(header.command, .openSession)
        XCTAssertEqual(header.totalLength, 6)
    }

    func testDSIHeaderTickle() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x05,                   // Command: Tickle (5)
            0x00, 0x00,             // Request ID: 0
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        XCTAssertEqual(header.command, .tickle)
    }

    func testDSIHeaderWrite() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x06,                   // Command: Write (6)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x20, // Write Offset: 32
            0x00, 0x00, 0x01, 0x00, // Total Length: 256
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        XCTAssertEqual(header.command, .write)
        XCTAssertEqual(header.errorCode, 32)  // Write offset stored in errorCode field
        XCTAssertEqual(header.totalLength, 256)
    }

    func testDSIHeaderAttention() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x08,                   // Command: Attention (8)
            0x00, 0x00,             // Request ID: 0
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x02, // Total Length: 2
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        XCTAssertEqual(header.command, .attention)
    }

    func testDSIHeaderWithErrorCode() throws {
        // AFP error in response (-5000 as signed, 0xFFFFEC78 unsigned)
        let data = Data([
            0x01,                   // Flags: Reply
            0x02,                   // Command: Command
            0x00, 0x01,             // Request ID: 1
            0xFF, 0xFF, 0xEC, 0x78, // Error Code: -5000
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        XCTAssertEqual(Int32(bitPattern: header.errorCode), -5000)
    }

    func testDSIHeaderLargeRequestID() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x02,                   // Command: Command
            0xFF, 0xFF,             // Request ID: 65535
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        XCTAssertEqual(header.requestID, 65535)
    }

    func testDSIHeaderLargeTotalLength() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x02,                   // Command: Command
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x10, 0x00, 0x00, // Total Length: 1048576 (1MB)
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        XCTAssertEqual(header.totalLength, 1048576)
    }

    // MARK: - Error Cases

    func testDSIHeaderTooShort() {
        // Only 15 bytes (needs 16)
        let data = Data([
            0x00, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00
        ])

        XCTAssertThrowsError(try DSIHeader(data: data)) { error in
            guard case DSIError.invalidHeader = error else {
                XCTFail("Expected invalidHeader error, got \(error)")
                return
            }
        }
    }

    func testDSIHeaderEmpty() {
        let data = Data()

        XCTAssertThrowsError(try DSIHeader(data: data)) { error in
            guard case DSIError.invalidHeader = error else {
                XCTFail("Expected invalidHeader error, got \(error)")
                return
            }
        }
    }

    func testDSIHeaderUnknownCommand() {
        // Command 0x99 doesn't exist
        let data = Data([
            0x00,                   // Flags: Request
            0x99,                   // Command: Unknown
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        XCTAssertThrowsError(try DSIHeader(data: data)) { error in
            guard case DSIError.unknownCommand(let cmd) = error else {
                XCTFail("Expected unknownCommand error, got \(error)")
                return
            }
            XCTAssertEqual(cmd, 0x99)
        }
    }

    func testDSIHeaderUnknownCommandZero() {
        // Command 0x00 doesn't exist
        let data = Data([
            0x00,                   // Flags: Request
            0x00,                   // Command: Invalid (0)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        XCTAssertThrowsError(try DSIHeader(data: data)) { error in
            guard case DSIError.unknownCommand(let cmd) = error else {
                XCTFail("Expected unknownCommand error, got \(error)")
                return
            }
            XCTAssertEqual(cmd, 0x00)
        }
    }

    // MARK: - DSICommand Tests

    func testDSICommandDescriptions() {
        XCTAssertEqual(DSICommand.closeSession.description, "CloseSession")
        XCTAssertEqual(DSICommand.command.description, "Command")
        XCTAssertEqual(DSICommand.getStatus.description, "GetStatus")
        XCTAssertEqual(DSICommand.openSession.description, "OpenSession")
        XCTAssertEqual(DSICommand.tickle.description, "Tickle")
        XCTAssertEqual(DSICommand.write.description, "Write")
        XCTAssertEqual(DSICommand.attention.description, "Attention")
    }

    func testDSICommandRawValues() {
        XCTAssertEqual(DSICommand.closeSession.rawValue, 1)
        XCTAssertEqual(DSICommand.command.rawValue, 2)
        XCTAssertEqual(DSICommand.getStatus.rawValue, 3)
        XCTAssertEqual(DSICommand.openSession.rawValue, 4)
        XCTAssertEqual(DSICommand.tickle.rawValue, 5)
        XCTAssertEqual(DSICommand.write.rawValue, 6)
        XCTAssertEqual(DSICommand.attention.rawValue, 8)
    }

    // MARK: - DSI Header with Extra Data

    func testDSIHeaderExtraDataIgnored() throws {
        // 20 bytes - 16 byte header + 4 extra bytes
        let data = Data([
            0x00, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x10,
            0x00, 0x00, 0x00, 0x00,
            0xDE, 0xAD, 0xBE, 0xEF  // Extra data (payload start)
        ])

        let header = try DSIHeader(data: data)
        XCTAssertEqual(header.command, .command)
        XCTAssertEqual(header.totalLength, 16)
        // Extra bytes should be ignored by header parsing
    }
}
