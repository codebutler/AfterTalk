// DSIHeaderTests.swift
// AfterTalk Tests
//
// Tests for DSI header parsing

import Testing
import Foundation
@testable import AFPProtocol

@Suite("DSI Header Tests")
struct DSIHeaderTests {

    /// Helper to build header data
    func buildHeaderData(
        flags: UInt8 = 0x00,
        command: UInt8 = 0x02,
        requestID: UInt16 = 1,
        errorCode: UInt32 = 0,
        totalLength: UInt32 = 0,
        reserved: UInt32 = 0
    ) -> Data {
        var data = Data()
        data.append(flags)
        data.append(command)
        data.append(UInt8((requestID >> 8) & 0xFF))
        data.append(UInt8(requestID & 0xFF))
        data.append(UInt8((errorCode >> 24) & 0xFF))
        data.append(UInt8((errorCode >> 16) & 0xFF))
        data.append(UInt8((errorCode >> 8) & 0xFF))
        data.append(UInt8(errorCode & 0xFF))
        data.append(UInt8((totalLength >> 24) & 0xFF))
        data.append(UInt8((totalLength >> 16) & 0xFF))
        data.append(UInt8((totalLength >> 8) & 0xFF))
        data.append(UInt8(totalLength & 0xFF))
        data.append(UInt8((reserved >> 24) & 0xFF))
        data.append(UInt8((reserved >> 16) & 0xFF))
        data.append(UInt8((reserved >> 8) & 0xFF))
        data.append(UInt8(reserved & 0xFF))
        return data
    }

    // MARK: - Size Tests

    @Test("Header size constant is 16")
    func headerSizeConstant() {
        #expect(DSIHeader.size == 16)
    }

    // MARK: - Parsing Tests

    @Test("Parse valid header succeeds")
    func parseValidHeader() throws {
        let data = buildHeaderData(
            flags: 0x01,
            command: DSICommand.command.rawValue,
            requestID: 0x1234,
            errorCode: 0x56789ABC,
            totalLength: 0xDEF01234
        )

        let header = try DSIHeader(data: data)

        #expect(header.flags == 0x01)
        #expect(header.command == .command)
        #expect(header.requestID == 0x1234)
        #expect(header.errorCode == 0x56789ABC)
        #expect(header.totalLength == 0xDEF01234)
    }

    @Test("Parse all command types")
    func parseAllCommands() throws {
        let commandBytes: [(UInt8, DSICommand)] = [
            (1, .closeSession),
            (2, .command),
            (3, .getStatus),
            (4, .openSession),
            (5, .tickle),
            (6, .write),
            (8, .attention)
        ]

        for (byte, expected) in commandBytes {
            let data = buildHeaderData(command: byte)
            let header = try DSIHeader(data: data)
            #expect(header.command == expected, "Byte \(byte) should parse to \(expected)")
        }
    }

    @Test("Parse too short data throws invalidHeader")
    func parseTooShortThrows() {
        let shortData = Data(repeating: 0, count: 15)  // Need 16

        #expect(throws: DSIError.self) {
            _ = try DSIHeader(data: shortData)
        }
    }

    @Test("Parse empty data throws invalidHeader")
    func parseEmptyThrows() {
        #expect(throws: DSIError.self) {
            _ = try DSIHeader(data: Data())
        }
    }

    @Test("Parse unknown command throws unknownCommand")
    func parseUnknownCommandThrows() {
        let data = buildHeaderData(command: 0xFF)  // Invalid command

        do {
            _ = try DSIHeader(data: data)
            Issue.record("Should have thrown")
        } catch DSIError.unknownCommand(let byte) {
            #expect(byte == 0xFF)
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }

    // MARK: - Request/Reply Detection Tests

    @Test("isRequest true when flags is 0x00")
    func isRequestTrueForFlagsZero() throws {
        let data = buildHeaderData(flags: 0x00)
        let header = try DSIHeader(data: data)

        #expect(header.isRequest)
        #expect(!header.isReply)
    }

    @Test("isReply true when flags is 0x01")
    func isReplyTrueForFlagsOne() throws {
        let data = buildHeaderData(flags: 0x01)
        let header = try DSIHeader(data: data)

        #expect(header.isReply)
        #expect(!header.isRequest)
    }

    // MARK: - Memberwise Initializer Tests

    @Test("Memberwise initializer creates valid header")
    func memberwiseInitializer() {
        let header = DSIHeader(
            flags: 0x00,
            command: .openSession,
            requestID: 100,
            errorCode: 0,
            totalLength: 50
        )

        #expect(header.flags == 0x00)
        #expect(header.command == .openSession)
        #expect(header.requestID == 100)
        #expect(header.errorCode == 0)
        #expect(header.totalLength == 50)
        #expect(header.reserved == 0)
    }

    // MARK: - Equality Tests

    @Test("Headers with same values are equal")
    func equalHeaders() {
        let header1 = DSIHeader(
            flags: 0x00,
            command: .command,
            requestID: 1,
            errorCode: 0,
            totalLength: 100
        )
        let header2 = DSIHeader(
            flags: 0x00,
            command: .command,
            requestID: 1,
            errorCode: 0,
            totalLength: 100
        )

        #expect(header1 == header2)
    }

    @Test("Headers with different values are not equal")
    func unequalHeaders() {
        let header1 = DSIHeader(
            flags: 0x00,
            command: .command,
            requestID: 1,
            errorCode: 0,
            totalLength: 100
        )
        let header2 = DSIHeader(
            flags: 0x00,
            command: .command,
            requestID: 2,  // Different
            errorCode: 0,
            totalLength: 100
        )

        #expect(header1 != header2)
    }

    // MARK: - Extra Data Tests

    @Test("Parse header with extra data succeeds")
    func parseWithExtraData() throws {
        var data = buildHeaderData(requestID: 42)
        data.append(contentsOf: [0xFF, 0xFF, 0xFF])  // Extra bytes

        let header = try DSIHeader(data: data)

        #expect(header.requestID == 42)
    }
}
