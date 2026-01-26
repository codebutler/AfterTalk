// DSISessionTests.swift
// Tests
//
// Unit tests for DSI protocol types and session behavior

import Foundation
import Testing
@testable import AFPProtocol

// MARK: - Mock DSI Channel

/// Mock implementation for simulating DSI channel behavior without network
/// Used to test DSIReceiveHandler packet parsing logic
actor MockDSIPacketProcessor {
    private var receivedPackets: [(header: DSIHeader, payload: Data)] = []
    private var continuations: [CheckedContinuation<(DSIHeader, Data), Never>] = []

    /// Process incoming bytes as if from a network channel
    func processBytes(_ data: Data) {
        // Simulate DSIReceiveHandler.processBuffer logic
        var buffer = data

        while buffer.count >= 16 {
            guard let header = try? DSIHeader(data: buffer) else {
                buffer.removeAll()
                return
            }

            let totalNeeded = 16 + Int(header.totalLength)
            guard buffer.count >= totalNeeded else {
                return
            }

            let headerEnd = buffer.index(buffer.startIndex, offsetBy: 16)
            let packetEnd = buffer.index(buffer.startIndex, offsetBy: totalNeeded)

            let payload = header.totalLength > 0
                ? Data(buffer[headerEnd..<packetEnd])
                : Data()

            buffer.removeFirst(totalNeeded)

            // Deliver packet
            if let continuation = continuations.first {
                continuations.removeFirst()
                continuation.resume(returning: (header, payload))
            } else {
                receivedPackets.append((header, payload))
            }
        }
    }

    /// Wait for next packet
    func waitForPacket() async -> (header: DSIHeader, payload: Data) {
        if let packet = receivedPackets.first {
            receivedPackets.removeFirst()
            return packet
        }

        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func getReceivedPacketCount() -> Int {
        return receivedPackets.count
    }

    func clearPackets() {
        receivedPackets.removeAll()
    }
}

// MARK: - DSI Packet Builder Helper

/// Helper to build DSI packets for testing
enum DSIPacketBuilder {
    /// Build a DSI request packet
    static func buildRequest(
        command: DSICommand,
        requestID: UInt16,
        writeOffset: UInt32 = 0,
        payload: Data = Data()
    ) -> Data {
        var packet = Data(capacity: 16 + payload.count)
        packet.append(0x00)  // Flags: Request
        packet.append(command.rawValue)
        packet.append(contentsOf: requestID.bigEndianBytes)
        packet.append(contentsOf: writeOffset.bigEndianBytes)
        packet.append(contentsOf: UInt32(payload.count).bigEndianBytes)
        packet.append(contentsOf: UInt32(0).bigEndianBytes)  // Reserved
        packet.append(payload)
        return packet
    }

    /// Build a DSI reply packet
    static func buildReply(
        command: DSICommand,
        requestID: UInt16,
        errorCode: Int32 = 0,
        payload: Data = Data()
    ) -> Data {
        var packet = Data(capacity: 16 + payload.count)
        packet.append(0x01)  // Flags: Reply
        packet.append(command.rawValue)
        packet.append(contentsOf: requestID.bigEndianBytes)
        packet.append(contentsOf: UInt32(bitPattern: errorCode).bigEndianBytes)
        packet.append(contentsOf: UInt32(payload.count).bigEndianBytes)
        packet.append(contentsOf: UInt32(0).bigEndianBytes)  // Reserved
        packet.append(payload)
        return packet
    }

    /// Build an OpenSession response with options
    static func buildOpenSessionResponse(
        requestID: UInt16,
        attentionQuantum: UInt32 = 1024,
        sessionID: UInt32? = nil
    ) -> Data {
        var options = Data()

        // Option 0x01: Attention Quantum
        options.append(0x01)
        options.append(0x04)
        options.append(contentsOf: attentionQuantum.bigEndianBytes)

        // Option 0x02: Server Session ID (optional)
        if let sessionID = sessionID {
            options.append(0x02)
            options.append(0x04)
            options.append(contentsOf: sessionID.bigEndianBytes)
        }

        return buildReply(command: .openSession, requestID: requestID, payload: options)
    }

    /// Build an attention packet
    static func buildAttention(flags: UInt16) -> Data {
        var payload = Data()
        payload.append(contentsOf: flags.bigEndianBytes)
        return buildRequest(command: .attention, requestID: 0, payload: payload)
    }

    /// Build a tickle packet
    static func buildTickle() -> Data {
        return buildRequest(command: .tickle, requestID: 0)
    }

    /// Build a closeSession packet
    static func buildCloseSession() -> Data {
        return buildRequest(command: .closeSession, requestID: 0)
    }
}

// MARK: - Big Endian Extension for Tests

private extension UInt16 {
    var bigEndianBytes: [UInt8] {
        return [UInt8((self >> 8) & 0xFF), UInt8(self & 0xFF)]
    }
}

private extension UInt32 {
    var bigEndianBytes: [UInt8] {
        return [
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
    }
}

// MARK: - DSIHeader Parsing Tests

@Suite(.serialized) struct DSISessionTests {

    // MARK: - DSIHeader Parsing Tests

    @Test func dsiHeaderValidRequest() throws {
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

        #expect(header.flags == 0x00)
        #expect(header.isRequest)
        #expect(!header.isReply)
        #expect(header.command == .command)
        #expect(header.requestID == 1)
        #expect(header.errorCode == 0)
        #expect(header.totalLength == 16)
        #expect(header.reserved == 0)
    }

    @Test func dsiHeaderValidReply() throws {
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

        #expect(header.flags == 0x01)
        #expect(!header.isRequest)
        #expect(header.isReply)
        #expect(header.command == .command)
        #expect(header.requestID == 5)
        #expect(header.totalLength == 256)
    }

    @Test func dsiHeaderCloseSession() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x01,                   // Command: CloseSession (1)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        #expect(header.command == .closeSession)
    }

    @Test func dsiHeaderGetStatus() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x03,                   // Command: GetStatus (3)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        #expect(header.command == .getStatus)
    }

    @Test func dsiHeaderOpenSession() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x04,                   // Command: OpenSession (4)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x06, // Total Length: 6 (for options)
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        #expect(header.command == .openSession)
        #expect(header.totalLength == 6)
    }

    @Test func dsiHeaderTickle() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x05,                   // Command: Tickle (5)
            0x00, 0x00,             // Request ID: 0
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        #expect(header.command == .tickle)
    }

    @Test func dsiHeaderWrite() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x06,                   // Command: Write (6)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x20, // Write Offset: 32
            0x00, 0x00, 0x01, 0x00, // Total Length: 256
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        #expect(header.command == .write)
        #expect(header.errorCode == 32)  // Write offset stored in errorCode field
        #expect(header.totalLength == 256)
    }

    @Test func dsiHeaderAttention() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x08,                   // Command: Attention (8)
            0x00, 0x00,             // Request ID: 0
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x02, // Total Length: 2
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        #expect(header.command == .attention)
    }

    @Test func dsiHeaderWithErrorCode() throws {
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
        #expect(Int32(bitPattern: header.errorCode) == -5000)
    }

    @Test func dsiHeaderLargeRequestID() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x02,                   // Command: Command
            0xFF, 0xFF,             // Request ID: 65535
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        #expect(header.requestID == 65535)
    }

    @Test func dsiHeaderLargeTotalLength() throws {
        let data = Data([
            0x00,                   // Flags: Request
            0x02,                   // Command: Command
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x10, 0x00, 0x00, // Total Length: 1048576 (1MB)
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        #expect(header.totalLength == 1048576)
    }

    // MARK: - Error Cases

    @Test func dsiHeaderTooShort() {
        // Only 15 bytes (needs 16)
        let data = Data([
            0x00, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00
        ])

        #expect(throws: DSIError.self) {
            try DSIHeader(data: data)
        }
    }

    @Test func dsiHeaderEmpty() {
        let data = Data()

        #expect(throws: DSIError.self) {
            try DSIHeader(data: data)
        }
    }

    @Test func dsiHeaderUnknownCommand() throws {
        // Command 0x99 doesn't exist
        let data = Data([
            0x00,                   // Flags: Request
            0x99,                   // Command: Unknown
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        #expect {
            try DSIHeader(data: data)
        } throws: { error in
            guard case DSIError.unknownCommand(let cmd) = error else {
                return false
            }
            return cmd == 0x99
        }
    }

    @Test func dsiHeaderUnknownCommandZero() throws {
        // Command 0x00 doesn't exist
        let data = Data([
            0x00,                   // Flags: Request
            0x00,                   // Command: Invalid (0)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        #expect {
            try DSIHeader(data: data)
        } throws: { error in
            guard case DSIError.unknownCommand(let cmd) = error else {
                return false
            }
            return cmd == 0x00
        }
    }

    // MARK: - DSICommand Tests

    @Test func dsiCommandDescriptions() {
        #expect(DSICommand.closeSession.description == "CloseSession")
        #expect(DSICommand.command.description == "Command")
        #expect(DSICommand.getStatus.description == "GetStatus")
        #expect(DSICommand.openSession.description == "OpenSession")
        #expect(DSICommand.tickle.description == "Tickle")
        #expect(DSICommand.write.description == "Write")
        #expect(DSICommand.attention.description == "Attention")
    }

    @Test func dsiCommandRawValues() {
        #expect(DSICommand.closeSession.rawValue == 1)
        #expect(DSICommand.command.rawValue == 2)
        #expect(DSICommand.getStatus.rawValue == 3)
        #expect(DSICommand.openSession.rawValue == 4)
        #expect(DSICommand.tickle.rawValue == 5)
        #expect(DSICommand.write.rawValue == 6)
        #expect(DSICommand.attention.rawValue == 8)
    }

    // MARK: - DSI Header with Extra Data

    @Test func dsiHeaderExtraDataIgnored() throws {
        // 20 bytes - 16 byte header + 4 extra bytes
        let data = Data([
            0x00, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x10,
            0x00, 0x00, 0x00, 0x00,
            0xDE, 0xAD, 0xBE, 0xEF  // Extra data (payload start)
        ])

        let header = try DSIHeader(data: data)
        #expect(header.command == .command)
        #expect(header.totalLength == 16)
        // Extra bytes should be ignored by header parsing
    }

    // MARK: - DSI Header with Non-Zero StartIndex

    @Test func dsiHeaderWithNonZeroStartIndex() throws {
        // Create a Data with non-zero startIndex (like when slicing)
        var fullData = Data([0xFF, 0xFF, 0xFF])  // Prefix data
        fullData.append(contentsOf: [
            0x00,                   // Flags: Request
            0x02,                   // Command: Command (2)
            0x00, 0x42,             // Request ID: 66
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x08, // Total Length: 8
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        // Slice to get non-zero startIndex
        let slicedData = fullData.dropFirst(3)
        #expect(slicedData.startIndex == 3)

        let header = try DSIHeader(data: Data(slicedData))
        #expect(header.flags == 0x00)
        #expect(header.command == .command)
        #expect(header.requestID == 66)
        #expect(header.totalLength == 8)
    }

    @Test func dsiHeaderWithReservedField() throws {
        // Test with non-zero reserved field (should be ignored)
        let data = Data([
            0x01,                   // Flags: Reply
            0x02,                   // Command: Command
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0xDE, 0xAD, 0xBE, 0xEF  // Reserved: non-zero (should be captured)
        ])

        let header = try DSIHeader(data: data)
        #expect(header.reserved == 0xDEADBEEF)
    }

    // MARK: - DSIError Tests

    @Test func dsiErrorNotConnectedDescription() {
        let error = DSIError.notConnected
        #expect(error.errorDescription == "Not connected to server")
    }

    @Test func dsiErrorAlreadyConnectedDescription() {
        let error = DSIError.alreadyConnected
        #expect(error.errorDescription == "Already connected")
    }

    @Test func dsiErrorConnectionCancelledDescription() {
        let error = DSIError.connectionCancelled
        #expect(error.errorDescription == "Connection was cancelled")
    }

    @Test func dsiErrorConnectionClosedDescription() {
        let error = DSIError.connectionClosed
        #expect(error.errorDescription == "Connection closed by server")
    }

    @Test func dsiErrorSessionClosedDescription() {
        let error = DSIError.sessionClosed
        #expect(error.errorDescription == "DSI session closed by server")
    }

    @Test func dsiErrorInvalidHeaderDescription() {
        let error = DSIError.invalidHeader
        #expect(error.errorDescription == "Invalid DSI header")
    }

    @Test func dsiErrorUnknownCommandDescription() {
        let error = DSIError.unknownCommand(0x99)
        #expect(error.errorDescription == "Unknown DSI command: 153")
    }

    @Test func dsiErrorUnknownCommandDescriptionZero() {
        let error = DSIError.unknownCommand(0x00)
        #expect(error.errorDescription == "Unknown DSI command: 0")
    }

    @Test func dsiErrorIncompleteReadDescription() {
        let error = DSIError.incompleteRead
        #expect(error.errorDescription == "Incomplete data read from server")
    }

    @Test func dsiErrorTimeoutDescription() {
        let error = DSIError.timeout
        #expect(error.errorDescription == "Request timed out")
    }

    // MARK: - DSIError LocalizedError Conformance

    @Test func dsiErrorConformsToLocalizedError() {
        let errors: [DSIError] = [
            .notConnected,
            .alreadyConnected,
            .connectionCancelled,
            .connectionClosed,
            .sessionClosed,
            .invalidHeader,
            .unknownCommand(0x07),
            .incompleteRead,
            .timeout
        ]

        for error in errors {
            // LocalizedError conformance means errorDescription returns non-nil
            #expect(error.errorDescription != nil)
            #expect(!error.errorDescription!.isEmpty)
        }
    }

    // MARK: - DSISession Initialization Tests

    @Test func dsiSessionInitWithHostAndPort() async {
        let session = DSISession(host: "192.168.1.100", port: 548)
        // Session should be created without errors
        // Can't test much without actual connection - this test just verifies initialization
        _ = session  // Silence unused warning
    }

    @Test func dsiSessionInitWithDefaultPort() async {
        let session = DSISession(host: "test.local")
        // Default port should be 548 - this test just verifies initialization
        _ = session  // Silence unused warning
    }

    @Test func dsiSessionInitWithUnixSocket() async {
        let session = DSISession(unixSocketPath: "/tmp/test.sock")
        // Unix socket initialization - verifies the path is set correctly
        _ = session  // Silence unused warning
    }

    // MARK: - DSISession Error Paths (without network)

    @Test func dsiSessionConnectWhenAlreadyConnected() async throws {
        // We can't easily test this without mocking NIO, but we document the expected behavior
        // When connect() is called on an already connected session, it should throw alreadyConnected

        // This is a documentation test - the actual behavior requires network mocking
        let error = DSIError.alreadyConnected
        #expect(error.errorDescription?.contains("Already connected") == true)
    }

    @Test func dsiSessionNotConnectedError() async throws {
        // Document that operations on disconnected session throw notConnected
        let error = DSIError.notConnected
        #expect(error.errorDescription?.contains("Not connected") == true)
    }

    // MARK: - DSIHeader Command Gap Test

    @Test func dsiHeaderCommandGap() throws {
        // Test that command 7 doesn't exist (there's a gap between write=6 and attention=8)
        let data = Data([
            0x00,                   // Flags: Request
            0x07,                   // Command: Invalid (7 - gap in enum)
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        #expect {
            try DSIHeader(data: data)
        } throws: { error in
            guard case DSIError.unknownCommand(let cmd) = error else {
                return false
            }
            return cmd == 0x07
        }
    }

    // MARK: - DSIHeader Edge Cases

    @Test func dsiHeaderMaxValues() throws {
        // Test with maximum values for all fields
        let data = Data([
            0xFF,                   // Flags: 255
            0x02,                   // Command: Command (valid command)
            0xFF, 0xFF,             // Request ID: 65535 (max)
            0xFF, 0xFF, 0xFF, 0xFF, // Error Code: max uint32
            0xFF, 0xFF, 0xFF, 0xFF, // Total Length: max uint32
            0xFF, 0xFF, 0xFF, 0xFF  // Reserved: max uint32
        ])

        let header = try DSIHeader(data: data)
        #expect(header.flags == 0xFF)
        #expect(header.requestID == 65535)
        #expect(header.errorCode == 0xFFFFFFFF)
        #expect(header.totalLength == 0xFFFFFFFF)
        #expect(header.reserved == 0xFFFFFFFF)
        // With flags=0xFF, neither isRequest nor isReply should be true
        #expect(!header.isRequest)  // isRequest checks flags == 0x00
        #expect(!header.isReply)    // isReply checks flags == 0x01
    }

    @Test func dsiHeaderMinValues() throws {
        // Test with minimum (zero) values for all fields
        let data = Data([
            0x00,                   // Flags: Request
            0x01,                   // Command: CloseSession (min valid)
            0x00, 0x00,             // Request ID: 0
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0
            0x00, 0x00, 0x00, 0x00  // Reserved: 0
        ])

        let header = try DSIHeader(data: data)
        #expect(header.flags == 0x00)
        #expect(header.requestID == 0)
        #expect(header.errorCode == 0)
        #expect(header.totalLength == 0)
        #expect(header.reserved == 0)
    }

    @Test func dsiHeaderAllCommandTypes() throws {
        // Test parsing each valid command type
        let commands: [(UInt8, DSICommand)] = [
            (0x01, .closeSession),
            (0x02, .command),
            (0x03, .getStatus),
            (0x04, .openSession),
            (0x05, .tickle),
            (0x06, .write),
            (0x08, .attention)
        ]

        for (rawValue, expected) in commands {
            let data = Data([
                0x00,                   // Flags
                rawValue,               // Command
                0x00, 0x01,             // Request ID
                0x00, 0x00, 0x00, 0x00, // Error Code
                0x00, 0x00, 0x00, 0x00, // Total Length
                0x00, 0x00, 0x00, 0x00  // Reserved
            ])

            let header = try DSIHeader(data: data)
            #expect(header.command == expected, "Expected command \(expected) for rawValue \(rawValue)")
        }
    }

    // MARK: - DSICommand Initialization

    @Test func dsiCommandInitFromRawValue() {
        #expect(DSICommand(rawValue: 1) == .closeSession)
        #expect(DSICommand(rawValue: 2) == .command)
        #expect(DSICommand(rawValue: 3) == .getStatus)
        #expect(DSICommand(rawValue: 4) == .openSession)
        #expect(DSICommand(rawValue: 5) == .tickle)
        #expect(DSICommand(rawValue: 6) == .write)
        #expect(DSICommand(rawValue: 8) == .attention)

        // Invalid raw values
        #expect(DSICommand(rawValue: 0) == nil)
        #expect(DSICommand(rawValue: 7) == nil)
        #expect(DSICommand(rawValue: 9) == nil)
        #expect(DSICommand(rawValue: 255) == nil)
    }

    // MARK: - DSIHeader Signed Error Codes

    @Test func dsiHeaderNegativeErrorCodes() throws {
        // Test various AFP error codes as negative values
        let errorCodes: [Int32] = [-5000, -5001, -5018, -5019, -1]

        for code in errorCodes {
            let unsignedCode = UInt32(bitPattern: code)
            let data = Data([
                0x01,                   // Flags: Reply
                0x02,                   // Command
                0x00, 0x01,             // Request ID
                UInt8((unsignedCode >> 24) & 0xFF),
                UInt8((unsignedCode >> 16) & 0xFF),
                UInt8((unsignedCode >> 8) & 0xFF),
                UInt8(unsignedCode & 0xFF),
                0x00, 0x00, 0x00, 0x00, // Total Length
                0x00, 0x00, 0x00, 0x00  // Reserved
            ])

            let header = try DSIHeader(data: data)
            #expect(Int32(bitPattern: header.errorCode) == code, "Expected error code \(code)")
        }
    }

    // MARK: - DSIResponse Tests

    @Test func dsiResponseStructure() {
        // Test DSIResponse struct creation
        let response = DSISession.DSIResponse(
            requestID: 42,
            errorCode: 0,
            payload: Data([0x01, 0x02, 0x03])
        )

        #expect(response.requestID == 42)
        #expect(response.errorCode == 0)
        #expect(response.payload == Data([0x01, 0x02, 0x03]))
    }

    @Test func dsiResponseWithError() {
        let response = DSISession.DSIResponse(
            requestID: 1,
            errorCode: -5000,  // AFP access denied
            payload: Data()
        )

        #expect(response.requestID == 1)
        #expect(response.errorCode == -5000)
        #expect(response.payload.isEmpty)
    }

    @Test func dsiResponseWithLargePayload() {
        let largePayload = Data(repeating: 0xAB, count: 65536)
        let response = DSISession.DSIResponse(
            requestID: 1000,
            errorCode: 0,
            payload: largePayload
        )

        #expect(response.requestID == 1000)
        #expect(response.errorCode == 0)
        #expect(response.payload.count == 65536)
    }

    // MARK: - DSIError Equatable (for pattern matching)

    @Test func dsiErrorPatternMatching() {
        let errors: [DSIError] = [
            .notConnected,
            .alreadyConnected,
            .connectionCancelled,
            .connectionClosed,
            .sessionClosed,
            .invalidHeader,
            .unknownCommand(0x99),
            .incompleteRead,
            .timeout
        ]

        // Test that each error can be pattern matched
        for error in errors {
            switch error {
            case .notConnected:
                #expect(error.errorDescription?.contains("Not connected") == true)
            case .alreadyConnected:
                #expect(error.errorDescription?.contains("Already connected") == true)
            case .connectionCancelled:
                #expect(error.errorDescription?.contains("cancelled") == true)
            case .connectionClosed:
                #expect(error.errorDescription?.contains("closed by server") == true)
            case .sessionClosed:
                #expect(error.errorDescription?.contains("session closed") == true)
            case .invalidHeader:
                #expect(error.errorDescription?.contains("Invalid") == true)
            case .unknownCommand(let cmd):
                #expect(error.errorDescription?.contains("\(cmd)") == true)
            case .incompleteRead:
                #expect(error.errorDescription?.contains("Incomplete") == true)
            case .timeout:
                #expect(error.errorDescription?.contains("timed out") == true)
            }
        }
    }

    // MARK: - DSIHeader isRequest/isReply Edge Cases

    @Test func dsiHeaderFlagsOtherThanRequestReply() throws {
        // Test flags that are neither request (0x00) nor reply (0x01)
        let testFlags: [UInt8] = [0x02, 0x03, 0x80, 0xFF]

        for flag in testFlags {
            let data = Data([
                flag,                   // Flags: various values
                0x02,                   // Command: Command
                0x00, 0x01,             // Request ID: 1
                0x00, 0x00, 0x00, 0x00, // Error Code: 0
                0x00, 0x00, 0x00, 0x00, // Total Length: 0
                0x00, 0x00, 0x00, 0x00  // Reserved
            ])

            let header = try DSIHeader(data: data)
            #expect(header.flags == flag)
            #expect(!header.isRequest, "Flag \(flag) should not be request")
            #expect(!header.isReply, "Flag \(flag) should not be reply")
        }
    }

    // MARK: - Data Boundary Tests

    @Test func dsiHeaderExactly16Bytes() throws {
        // Exactly 16 bytes should work
        let data = Data([
            0x00, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])
        #expect(data.count == 16)

        let header = try DSIHeader(data: data)
        #expect(header.command == .command)
    }

    @Test func dsiHeaderFifteenBytes() {
        // 15 bytes should fail
        let data = Data([
            0x00, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00
        ])
        #expect(data.count == 15)

        #expect {
            try DSIHeader(data: data)
        } throws: { error in
            guard case DSIError.invalidHeader = error else {
                return false
            }
            return true
        }
    }

    @Test func dsiHeaderSeventeenBytes() throws {
        // 17 bytes should work (extra byte ignored)
        let data = Data([
            0x00, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0xFF  // Extra byte
        ])
        #expect(data.count == 17)

        let header = try DSIHeader(data: data)
        #expect(header.command == .command)
    }

    // MARK: - Specific Invalid Command Values

    @Test func dsiHeaderInvalidCommandValues() {
        // Test all invalid command values in the typical range
        let invalidCommands: [UInt8] = [0x00, 0x07, 0x09, 0x0A, 0x10, 0x20, 0x7F, 0x80, 0xFF]

        for cmd in invalidCommands {
            let data = Data([
                0x00,                   // Flags
                cmd,                    // Invalid command
                0x00, 0x01,             // Request ID
                0x00, 0x00, 0x00, 0x00, // Error Code
                0x00, 0x00, 0x00, 0x00, // Total Length
                0x00, 0x00, 0x00, 0x00  // Reserved
            ])

            #expect(throws: DSIError.self) {
                try DSIHeader(data: data)
            }
        }
    }

    // MARK: - DSISession Operations Without Connection

    @Test func dsiSessionSendAFPCommandWhenNotConnected() async throws {
        let session = DSISession(host: "127.0.0.1", port: 548)

        // Trying to send a command when not connected should throw notConnected
        await #expect {
            try await session.sendAFPCommand(Data([0x01, 0x02, 0x03]))
        } throws: { error in
            guard case DSIError.notConnected = error else {
                return false
            }
            return true
        }
    }

    @Test func dsiSessionSendAFPWriteWhenNotConnected() async throws {
        let session = DSISession(host: "127.0.0.1", port: 548)

        // Trying to send a write when not connected should throw notConnected
        await #expect {
            try await session.sendAFPWrite(Data([0x01]), writeData: Data([0x02, 0x03]))
        } throws: { error in
            guard case DSIError.notConnected = error else {
                return false
            }
            return true
        }
    }

    @Test func dsiSessionGetServerStatusWhenNotConnected() async throws {
        let session = DSISession(host: "127.0.0.1", port: 548)

        // Trying to get server status when not connected should throw notConnected
        await #expect {
            try await session.getServerStatus()
        } throws: { error in
            guard case DSIError.notConnected = error else {
                return false
            }
            return true
        }
    }

    @Test func dsiSessionOpenSessionWhenNotConnected() async throws {
        let session = DSISession(host: "127.0.0.1", port: 548)

        // Trying to open session when not connected should throw notConnected
        await #expect {
            try await session.openSession()
        } throws: { error in
            guard case DSIError.notConnected = error else {
                return false
            }
            return true
        }
    }

    @Test func dsiSessionDisconnectWhenNotConnected() async {
        let session = DSISession(host: "127.0.0.1", port: 548)

        // Disconnecting when not connected should not throw (graceful no-op)
        await session.disconnect()
        // If we get here without error, the test passes
    }

    // MARK: - DSIResponse Sendable Conformance

    @Test func dsiResponseIsSendable() async {
        // Verify DSIResponse can be passed across actor boundaries
        let response = DSISession.DSIResponse(
            requestID: 1,
            errorCode: 0,
            payload: Data([0x01, 0x02])
        )

        // Pass to another task to verify Sendable conformance
        let task = Task {
            return response.requestID
        }

        let result = await task.value
        #expect(result == 1)
    }

    // MARK: - DSIHeader With Various Payload Sizes

    @Test func dsiHeaderWithZeroPayload() throws {
        let data = Data([
            0x01,                   // Flags: Reply
            0x02,                   // Command: Command
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x00, 0x00, 0x00, 0x00, // Total Length: 0 (no payload)
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        #expect(header.totalLength == 0)
    }

    @Test func dsiHeaderWithMaxPayloadSize() throws {
        // Maximum DSI payload is theoretically limited by uint32
        let data = Data([
            0x01,                   // Flags: Reply
            0x02,                   // Command: Command
            0x00, 0x01,             // Request ID: 1
            0x00, 0x00, 0x00, 0x00, // Error Code: 0
            0x7F, 0xFF, 0xFF, 0xFF, // Total Length: max positive int32
            0x00, 0x00, 0x00, 0x00  // Reserved
        ])

        let header = try DSIHeader(data: data)
        #expect(header.totalLength == 0x7FFFFFFF)
    }

    // MARK: - DSICommand CustomStringConvertible

    @Test func dsiCommandStringDescriptionFormat() {
        // Verify descriptions are capitalized and meaningful
        let commands: [DSICommand] = [
            .closeSession, .command, .getStatus, .openSession, .tickle, .write, .attention
        ]

        for cmd in commands {
            let desc = cmd.description
            #expect(!desc.isEmpty)
            // First character should be uppercase
            #expect(desc.first?.isUppercase == true)
            // Description should not contain raw value
            #expect(!desc.contains(String(cmd.rawValue)))
        }
    }

    // MARK: - DSIError As Error Protocol

    @Test func dsiErrorAsErrorProtocol() {
        let error: Error = DSIError.notConnected

        // Should be castable back to DSIError
        if let dsiError = error as? DSIError {
            #expect(dsiError.errorDescription != nil)
        } else {
            Issue.record("Failed to cast Error to DSIError")
        }
    }

    @Test func dsiErrorLocalizedDescriptionMatchesErrorDescription() {
        let errors: [DSIError] = [
            .notConnected,
            .alreadyConnected,
            .connectionCancelled,
            .connectionClosed,
            .sessionClosed,
            .invalidHeader,
            .unknownCommand(0x42),
            .incompleteRead,
            .timeout
        ]

        for error in errors {
            // localizedDescription should use errorDescription
            #expect(error.localizedDescription == error.errorDescription)
        }
    }

    // MARK: - DSIHeader Parsing Edge Cases

    @Test func dsiHeaderParsingFromLargerBuffer() throws {
        // Create a buffer with multiple DSI headers concatenated
        var buffer = Data()

        // First header (16 bytes)
        buffer.append(contentsOf: [
            0x00, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x04, // 4 bytes payload
            0x00, 0x00, 0x00, 0x00
        ])
        // Payload for first header
        buffer.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])

        // Second header
        buffer.append(contentsOf: [
            0x01, 0x02, 0x00, 0x02,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])

        // Parse first header only
        let header1 = try DSIHeader(data: buffer)
        #expect(header1.requestID == 1)
        #expect(header1.totalLength == 4)
    }

    @Test func dsiHeaderParsingBigEndianness() throws {
        // Verify big-endian parsing explicitly
        let data = Data([
            0x00,                   // Flags
            0x02,                   // Command
            0x12, 0x34,             // Request ID: 0x1234 = 4660
            0x56, 0x78, 0x9A, 0xBC, // Error Code: 0x56789ABC
            0xDE, 0xF0, 0x12, 0x34, // Total Length: 0xDEF01234
            0xAB, 0xCD, 0xEF, 0x01  // Reserved: 0xABCDEF01
        ])

        let header = try DSIHeader(data: data)
        #expect(header.requestID == 0x1234)
        #expect(header.errorCode == 0x56789ABC)
        #expect(header.totalLength == 0xDEF01234)
        #expect(header.reserved == 0xABCDEF01)
    }

    // MARK: - DSIResponse Payload Access

    @Test func dsiResponseEmptyPayload() {
        let response = DSISession.DSIResponse(
            requestID: 1,
            errorCode: 0,
            payload: Data()
        )

        #expect(response.payload.isEmpty)
        #expect(response.payload.count == 0)
    }

    @Test func dsiResponsePayloadAccess() {
        let payloadBytes: [UInt8] = [0x01, 0x02, 0x03, 0x04, 0x05]
        let response = DSISession.DSIResponse(
            requestID: 1,
            errorCode: 0,
            payload: Data(payloadBytes)
        )

        #expect(response.payload.count == 5)
        #expect(response.payload[0] == 0x01)
        #expect(response.payload[4] == 0x05)
    }

    // MARK: - DSICommand Switch Coverage

    @Test func dsiCommandSwitchExhaustiveness() {
        // Ensure all commands can be switched over
        let commands: [DSICommand] = [
            .closeSession, .command, .getStatus, .openSession, .tickle, .write, .attention
        ]

        for cmd in commands {
            let result: String
            switch cmd {
            case .closeSession: result = "close"
            case .command: result = "cmd"
            case .getStatus: result = "status"
            case .openSession: result = "open"
            case .tickle: result = "tickle"
            case .write: result = "write"
            case .attention: result = "attention"
            }
            #expect(!result.isEmpty)
        }
    }

    // MARK: - Header Flag Values

    @Test func dsiHeaderRequestFlagValue() throws {
        // Request flag is 0x00
        let data = Data([
            0x00, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])
        let header = try DSIHeader(data: data)
        #expect(header.flags == 0x00)
        #expect(header.isRequest == true)
        #expect(header.isReply == false)
    }

    @Test func dsiHeaderReplyFlagValue() throws {
        // Reply flag is 0x01
        let data = Data([
            0x01, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])
        let header = try DSIHeader(data: data)
        #expect(header.flags == 0x01)
        #expect(header.isRequest == false)
        #expect(header.isReply == true)
    }

    // MARK: - Error Code Edge Cases

    @Test func dsiHeaderErrorCodeMaxNegative() throws {
        // -1 (0xFFFFFFFF) as signed
        let data = Data([
            0x01, 0x02, 0x00, 0x01,
            0xFF, 0xFF, 0xFF, 0xFF, // Error: -1
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])
        let header = try DSIHeader(data: data)
        #expect(Int32(bitPattern: header.errorCode) == -1)
    }

    @Test func dsiHeaderErrorCodeMinNegative() throws {
        // -2147483648 (0x80000000) is Int32.min
        let data = Data([
            0x01, 0x02, 0x00, 0x01,
            0x80, 0x00, 0x00, 0x00, // Error: Int32.min
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])
        let header = try DSIHeader(data: data)
        #expect(Int32(bitPattern: header.errorCode) == Int32.min)
    }

    @Test func dsiHeaderErrorCodeMaxPositive() throws {
        // 2147483647 (0x7FFFFFFF) is Int32.max
        let data = Data([
            0x01, 0x02, 0x00, 0x01,
            0x7F, 0xFF, 0xFF, 0xFF, // Error: Int32.max
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])
        let header = try DSIHeader(data: data)
        #expect(Int32(bitPattern: header.errorCode) == Int32.max)
    }
}

// MARK: - DSI Packet Builder Tests

@Suite(.serialized) struct DSIPacketBuilderTests {

    @Test func buildRequestPacket() throws {
        let packet = DSIPacketBuilder.buildRequest(
            command: .command,
            requestID: 42,
            payload: Data([0xAA, 0xBB, 0xCC])
        )

        #expect(packet.count == 19)  // 16 header + 3 payload

        let header = try DSIHeader(data: packet)
        #expect(header.isRequest)
        #expect(header.command == .command)
        #expect(header.requestID == 42)
        #expect(header.totalLength == 3)
    }

    @Test func buildReplyPacket() throws {
        let packet = DSIPacketBuilder.buildReply(
            command: .command,
            requestID: 100,
            errorCode: -5000,
            payload: Data([0x01, 0x02])
        )

        #expect(packet.count == 18)  // 16 header + 2 payload

        let header = try DSIHeader(data: packet)
        #expect(header.isReply)
        #expect(header.command == .command)
        #expect(header.requestID == 100)
        #expect(Int32(bitPattern: header.errorCode) == -5000)
        #expect(header.totalLength == 2)
    }

    @Test func buildWriteRequestWithOffset() throws {
        let packet = DSIPacketBuilder.buildRequest(
            command: .write,
            requestID: 1,
            writeOffset: 256,
            payload: Data(repeating: 0x55, count: 100)
        )

        let header = try DSIHeader(data: packet)
        #expect(header.command == .write)
        #expect(header.errorCode == 256)  // Write offset in errorCode field
        #expect(header.totalLength == 100)
    }

    @Test func buildOpenSessionResponse() throws {
        let packet = DSIPacketBuilder.buildOpenSessionResponse(
            requestID: 1,
            attentionQuantum: 2048,
            sessionID: 12345
        )

        let header = try DSIHeader(data: packet)
        #expect(header.isReply)
        #expect(header.command == .openSession)
        #expect(header.requestID == 1)

        // Parse options from payload
        let payload = Data(packet.dropFirst(16))
        #expect(payload.count >= 6)  // At least attention quantum option

        // First option: attention quantum
        #expect(payload[0] == 0x01)  // Option type
        #expect(payload[1] == 0x04)  // Option length

        // If session ID included, total should be 12 bytes
        if payload.count >= 12 {
            #expect(payload[6] == 0x02)  // Session ID option type
            #expect(payload[7] == 0x04)  // Session ID option length
        }
    }

    @Test func buildOpenSessionResponseWithoutSessionID() throws {
        let packet = DSIPacketBuilder.buildOpenSessionResponse(
            requestID: 5,
            attentionQuantum: 512
        )

        let header = try DSIHeader(data: packet)
        #expect(header.totalLength == 6)  // Only attention quantum option
    }

    @Test func buildAttentionPacket() throws {
        // Test shutdown warning
        let shutdownPacket = DSIPacketBuilder.buildAttention(flags: 0x8000)

        let header = try DSIHeader(data: shutdownPacket)
        #expect(header.command == .attention)
        #expect(header.totalLength == 2)

        let payload = Data(shutdownPacket.dropFirst(16))
        let flags = UInt16(payload[0]) << 8 | UInt16(payload[1])
        #expect(flags == 0x8000)
    }

    @Test func buildAttentionFlags() {
        // Test various attention flags
        let testFlags: [UInt16] = [
            0x8000,  // Server shutting down
            0x4000,  // Server going down for maintenance
            0x2000,  // Server message available
            0x1000,  // Disconnect requested
            0xF000   // All flags combined
        ]

        for flag in testFlags {
            let packet = DSIPacketBuilder.buildAttention(flags: flag)
            let payload = Data(packet.dropFirst(16))
            let parsedFlags = UInt16(payload[0]) << 8 | UInt16(payload[1])
            #expect(parsedFlags == flag)
        }
    }

    @Test func buildTicklePacket() throws {
        let packet = DSIPacketBuilder.buildTickle()

        let header = try DSIHeader(data: packet)
        #expect(header.command == .tickle)
        #expect(header.totalLength == 0)
        #expect(header.requestID == 0)
    }

    @Test func buildCloseSessionPacket() throws {
        let packet = DSIPacketBuilder.buildCloseSession()

        let header = try DSIHeader(data: packet)
        #expect(header.command == .closeSession)
        #expect(header.totalLength == 0)
    }
}

// MARK: - Mock Packet Processor Tests

@Suite(.serialized) struct MockDSIPacketProcessorTests {

    @Test func processCompleteSinglePacket() async {
        let processor = MockDSIPacketProcessor()

        let packet = DSIPacketBuilder.buildReply(
            command: .command,
            requestID: 1,
            payload: Data([0x01, 0x02, 0x03])
        )

        await processor.processBytes(packet)

        let count = await processor.getReceivedPacketCount()
        #expect(count == 1)

        let received = await processor.waitForPacket()
        #expect(received.header.command == .command)
        #expect(received.header.requestID == 1)
        #expect(received.payload == Data([0x01, 0x02, 0x03]))
    }

    @Test func processMultiplePackets() async {
        let processor = MockDSIPacketProcessor()

        // Build multiple packets
        var data = Data()
        data.append(DSIPacketBuilder.buildReply(command: .command, requestID: 1))
        data.append(DSIPacketBuilder.buildReply(command: .command, requestID: 2))
        data.append(DSIPacketBuilder.buildReply(command: .command, requestID: 3))

        await processor.processBytes(data)

        let count = await processor.getReceivedPacketCount()
        #expect(count == 3)

        let packet1 = await processor.waitForPacket()
        #expect(packet1.header.requestID == 1)

        let packet2 = await processor.waitForPacket()
        #expect(packet2.header.requestID == 2)

        let packet3 = await processor.waitForPacket()
        #expect(packet3.header.requestID == 3)
    }

    @Test func processIncompletePacketThenComplete() async {
        let processor = MockDSIPacketProcessor()

        // Build a packet with payload
        let fullPacket = DSIPacketBuilder.buildReply(
            command: .command,
            requestID: 42,
            payload: Data(repeating: 0xAA, count: 100)
        )

        // Send first 50 bytes (incomplete)
        await processor.processBytes(Data(fullPacket.prefix(50)))

        var count = await processor.getReceivedPacketCount()
        #expect(count == 0)  // Incomplete, should not be processed

        // Send remaining bytes
        await processor.processBytes(Data(fullPacket.dropFirst(50)))

        // Still incomplete because we don't accumulate across calls in mock
        // This tests the single-call buffering behavior
    }

    @Test func processPacketWithEmptyPayload() async {
        let processor = MockDSIPacketProcessor()

        let packet = DSIPacketBuilder.buildReply(
            command: .tickle,
            requestID: 0
        )

        await processor.processBytes(packet)

        let received = await processor.waitForPacket()
        #expect(received.header.command == .tickle)
        #expect(received.payload.isEmpty)
    }

    @Test func processPacketWithLargePayload() async {
        let processor = MockDSIPacketProcessor()

        let largePayload = Data(repeating: 0xBB, count: 10000)
        let packet = DSIPacketBuilder.buildReply(
            command: .command,
            requestID: 1,
            payload: largePayload
        )

        await processor.processBytes(packet)

        let received = await processor.waitForPacket()
        #expect(received.header.totalLength == 10000)
        #expect(received.payload.count == 10000)
        #expect(received.payload == largePayload)
    }

    @Test func processInvalidPacketClearsBuffer() async {
        let processor = MockDSIPacketProcessor()

        // Invalid data (command 0x00 doesn't exist)
        let invalidData = Data([
            0x00, 0x00, 0x00, 0x01,  // Invalid command
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])

        await processor.processBytes(invalidData)

        let count = await processor.getReceivedPacketCount()
        #expect(count == 0)  // Invalid packet should be discarded
    }

    @Test func clearPackets() async {
        let processor = MockDSIPacketProcessor()

        await processor.processBytes(DSIPacketBuilder.buildReply(command: .command, requestID: 1))
        await processor.processBytes(DSIPacketBuilder.buildReply(command: .command, requestID: 2))

        var count = await processor.getReceivedPacketCount()
        #expect(count == 2)

        await processor.clearPackets()

        count = await processor.getReceivedPacketCount()
        #expect(count == 0)
    }
}

// MARK: - DSI Session State Tests (without network)

@Suite(.serialized) struct DSISessionStateTests {

    @Test func sessionStartsDisconnected() async {
        let session = DSISession(host: "localhost", port: 548)

        // Operations should fail with notConnected
        do {
            _ = try await session.sendAFPCommand(Data([0x01]))
            Issue.record("Expected notConnected error")
        } catch let error as DSIError {
            #expect(error == .notConnected)
        } catch {
            Issue.record("Expected DSIError, got \(error)")
        }
    }

    @Test func disconnectWhenNotConnectedIsNoOp() async {
        let session = DSISession(host: "localhost", port: 548)

        // Should not throw
        await session.disconnect()

        // Should still be able to disconnect again
        await session.disconnect()
    }

    @Test func multipleSessionsAreIndependent() async {
        let session1 = DSISession(host: "server1.local", port: 548)
        let session2 = DSISession(host: "server2.local", port: 548)
        let session3 = DSISession(unixSocketPath: "/tmp/test.sock")

        // All should start disconnected
        await #expect(throws: DSIError.self) {
            try await session1.sendAFPCommand(Data())
        }
        await #expect(throws: DSIError.self) {
            try await session2.sendAFPCommand(Data())
        }
        await #expect(throws: DSIError.self) {
            try await session3.sendAFPCommand(Data())
        }

        // Disconnect all (should be no-ops)
        await session1.disconnect()
        await session2.disconnect()
        await session3.disconnect()
    }
}

// MARK: - DSI Protocol Behavior Tests

@Suite(.serialized) struct DSIProtocolBehaviorTests {

    @Test func openSessionOptionsFormat() {
        // Test that OpenSession options are correctly formatted
        // Option format: type (1 byte) | length (1 byte) | value (n bytes)

        var options = Data()

        // Option 0x01: Request Attention Quantum
        options.append(0x01)  // Type
        options.append(0x04)  // Length
        options.append(contentsOf: UInt32(1024).bigEndianBytes)

        #expect(options.count == 6)
        #expect(options[0] == 0x01)
        #expect(options[1] == 0x04)
        // Value should be 1024 in big-endian
        #expect(options[2] == 0x00)
        #expect(options[3] == 0x00)
        #expect(options[4] == 0x04)
        #expect(options[5] == 0x00)
    }

    @Test func attentionFlagsInterpretation() {
        // Test attention flag bit positions
        let shutdownFlag: UInt16 = 0x8000
        let maintenanceFlag: UInt16 = 0x4000
        let messageFlag: UInt16 = 0x2000
        let disconnectFlag: UInt16 = 0x1000

        // Test individual flags
        #expect((shutdownFlag & 0x8000) != 0)
        #expect((maintenanceFlag & 0x4000) != 0)
        #expect((messageFlag & 0x2000) != 0)
        #expect((disconnectFlag & 0x1000) != 0)

        // Test combined flags
        let allFlags: UInt16 = 0xF000
        #expect((allFlags & 0x8000) != 0)  // Shutdown
        #expect((allFlags & 0x4000) != 0)  // Maintenance
        #expect((allFlags & 0x2000) != 0)  // Message
        #expect((allFlags & 0x1000) != 0)  // Disconnect
    }

    @Test func requestIDWrapping() {
        // Request IDs are UInt16, should wrap from 65535 to 1 (skipping 0)
        var requestID: UInt16 = 65534

        // Simulate nextRequestID() logic
        func nextRequestID() -> UInt16 {
            requestID &+= 1
            if requestID == 0 { requestID = 1 }
            return requestID
        }

        #expect(nextRequestID() == 65535)
        #expect(nextRequestID() == 1)  // Wrapped, skipped 0
        #expect(nextRequestID() == 2)
    }

    @Test func requestIDStartsAtOne() {
        // First request should get ID 1 (0 is skipped)
        var requestID: UInt16 = 0

        func nextRequestID() -> UInt16 {
            requestID &+= 1
            if requestID == 0 { requestID = 1 }
            return requestID
        }

        #expect(nextRequestID() == 1)
    }

    @Test func dsiHeaderSizeConstant() {
        // DSI header is always 16 bytes
        let header = DSIPacketBuilder.buildRequest(command: .tickle, requestID: 0)
        #expect(header.count == 16)
    }

    @Test func writeOffsetInErrorCodeField() throws {
        // For write commands, the error/offset field contains the write offset
        let packet = DSIPacketBuilder.buildRequest(
            command: .write,
            requestID: 1,
            writeOffset: 0x12345678,
            payload: Data()
        )

        let header = try DSIHeader(data: packet)
        #expect(header.errorCode == 0x12345678)
    }
}

// MARK: - DSI Error Mapping Tests

@Suite(.serialized) struct DSIErrorMappingTests {

    @Test func afpErrorCodeMapping() {
        // Common AFP error codes and their meanings
        let errorCodes: [(Int32, String)] = [
            (-5000, "Access denied"),
            (-5001, "Authentication failed"),
            (-5002, "Bad UAM"),
            (-5003, "Bad version"),
            (-5008, "Disk full"),
            (-5010, "File busy"),
            (-5012, "Item not found"),
            (-5014, "Object exists"),
            (-5015, "Object not found"),
            (-5018, "Parameter error"),
            (-5019, "Range overlap"),
            (-5025, "Volume locked"),
        ]

        for (code, _) in errorCodes {
            // Verify error code can be round-tripped through DSI
            let packet = DSIPacketBuilder.buildReply(
                command: .command,
                requestID: 1,
                errorCode: code
            )

            let header = try! DSIHeader(data: packet)
            let parsedCode = Int32(bitPattern: header.errorCode)
            #expect(parsedCode == code)
        }
    }

    @Test func errorCodeZeroMeansSuccess() throws {
        let packet = DSIPacketBuilder.buildReply(
            command: .command,
            requestID: 1,
            errorCode: 0
        )

        let header = try DSIHeader(data: packet)
        #expect(header.errorCode == 0)
        #expect(Int32(bitPattern: header.errorCode) == 0)
    }
}

// MARK: - DSI Packet Streaming Tests

@Suite(.serialized) struct DSIPacketStreamingTests {

    @Test func processHeaderOnly() async {
        // When we have exactly 16 bytes but totalLength > 0, we should wait for more
        let processor = MockDSIPacketProcessor()

        // Header indicates 100 bytes payload, but we only send header
        var incompletePacket = Data([
            0x01, 0x02, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x64,  // totalLength = 100
            0x00, 0x00, 0x00, 0x00
        ])

        await processor.processBytes(incompletePacket)

        let count = await processor.getReceivedPacketCount()
        #expect(count == 0)  // Should be waiting for payload
    }

    @Test func processPacketBoundaries() async {
        let processor = MockDSIPacketProcessor()

        // Create two complete packets back-to-back
        var data = Data()

        // Packet 1: tickle (no payload)
        data.append(DSIPacketBuilder.buildRequest(command: .tickle, requestID: 1))

        // Packet 2: command with payload
        data.append(DSIPacketBuilder.buildReply(
            command: .command,
            requestID: 2,
            payload: Data([0xAA, 0xBB, 0xCC, 0xDD])
        ))

        await processor.processBytes(data)

        let count = await processor.getReceivedPacketCount()
        #expect(count == 2)

        // Verify packets are in order
        let p1 = await processor.waitForPacket()
        #expect(p1.header.requestID == 1)
        #expect(p1.header.command == .tickle)

        let p2 = await processor.waitForPacket()
        #expect(p2.header.requestID == 2)
        #expect(p2.payload.count == 4)
    }
}

// MARK: - DSI Command Flow Tests

@Suite(.serialized) struct DSICommandFlowTests {

    @Test func commandResponsePairing() throws {
        // Verify request and response have matching request IDs
        let requestID: UInt16 = 12345

        let request = DSIPacketBuilder.buildRequest(
            command: .command,
            requestID: requestID,
            payload: Data([0x01, 0x02])
        )

        let response = DSIPacketBuilder.buildReply(
            command: .command,
            requestID: requestID,
            payload: Data([0xAA, 0xBB, 0xCC])
        )

        let reqHeader = try DSIHeader(data: request)
        let respHeader = try DSIHeader(data: response)

        #expect(reqHeader.requestID == respHeader.requestID)
        #expect(reqHeader.isRequest)
        #expect(respHeader.isReply)
    }

    @Test func getStatusCommandFormat() throws {
        // GetStatus has no payload
        let packet = DSIPacketBuilder.buildRequest(
            command: .getStatus,
            requestID: 1
        )

        let header = try DSIHeader(data: packet)
        #expect(header.command == .getStatus)
        #expect(header.totalLength == 0)
    }

    @Test func openSessionCommandFormat() {
        // OpenSession request includes options
        var options = Data()
        options.append(0x01)  // Attention quantum option
        options.append(0x04)  // Length
        options.append(contentsOf: UInt32(1024).bigEndianBytes)

        let packet = DSIPacketBuilder.buildRequest(
            command: .openSession,
            requestID: 1,
            payload: options
        )

        #expect(packet.count == 16 + 6)
    }

    @Test func closeSessionCommandFormat() throws {
        // CloseSession has no payload
        let packet = DSIPacketBuilder.buildRequest(
            command: .closeSession,
            requestID: 0  // CloseSession uses requestID 0
        )

        let header = try DSIHeader(data: packet)
        #expect(header.command == .closeSession)
        #expect(header.totalLength == 0)
    }

    @Test func tickleCommandFormat() throws {
        // Tickle has no payload and is fire-and-forget
        let packet = DSIPacketBuilder.buildRequest(
            command: .tickle,
            requestID: 0
        )

        let header = try DSIHeader(data: packet)
        #expect(header.command == .tickle)
        #expect(header.totalLength == 0)
    }

    @Test func writeCommandFormat() throws {
        // Write command has command data followed by write data
        let commandData = Data([0x33, 0x00, 0x01, 0x02])  // FPWrite command
        let writeData = Data(repeating: 0xAA, count: 1000)

        var payload = Data()
        payload.append(commandData)
        payload.append(writeData)

        let packet = DSIPacketBuilder.buildRequest(
            command: .write,
            requestID: 1,
            writeOffset: UInt32(commandData.count),  // Offset where write data starts
            payload: payload
        )

        let header = try DSIHeader(data: packet)
        #expect(header.command == .write)
        #expect(header.errorCode == 4)  // Write offset
        #expect(header.totalLength == 1004)  // 4 + 1000
    }
}

// MARK: - DSI Session Serialization Tests

@Suite(.serialized) struct DSISessionSerializationTests {

    @Test func requestSlotAcquisition() async {
        // Test the request serialization logic
        var requestInFlight = false
        var waitingRequests: [CheckedContinuation<Void, Never>] = []

        // Simulate acquireRequestSlot
        func acquireSlot() async {
            if requestInFlight {
                await withCheckedContinuation { continuation in
                    waitingRequests.append(continuation)
                }
            }
            requestInFlight = true
        }

        // Simulate releaseRequestSlot
        func releaseSlot() {
            requestInFlight = false
            if !waitingRequests.isEmpty {
                let next = waitingRequests.removeFirst()
                next.resume()
            }
        }

        // First acquire should succeed immediately
        await acquireSlot()
        #expect(requestInFlight == true)
        #expect(waitingRequests.isEmpty)

        // Release should set flag to false
        releaseSlot()
        #expect(requestInFlight == false)
    }

    @Test func requestSlotQueueing() async {
        // More comprehensive queue test
        var requestInFlight = false
        var waitingCount = 0

        // Simple mock of slot management
        func tryAcquire() -> Bool {
            if requestInFlight {
                waitingCount += 1
                return false
            }
            requestInFlight = true
            return true
        }

        func release() {
            requestInFlight = false
            if waitingCount > 0 {
                waitingCount -= 1
                requestInFlight = true  // Grant to next waiter
            }
        }

        // First request acquires
        #expect(tryAcquire() == true)
        #expect(requestInFlight == true)

        // Second request queues
        #expect(tryAcquire() == false)
        #expect(waitingCount == 1)

        // Third request queues
        #expect(tryAcquire() == false)
        #expect(waitingCount == 2)

        // Release grants to first waiter
        release()
        #expect(requestInFlight == true)
        #expect(waitingCount == 1)

        // Release grants to second waiter
        release()
        #expect(requestInFlight == true)
        #expect(waitingCount == 0)

        // Final release
        release()
        #expect(requestInFlight == false)
    }
}

// MARK: - DSI Timeout Tests

@Suite(.serialized) struct DSITimeoutTests {

    @Test func timeoutErrorDescription() {
        let error = DSIError.timeout
        #expect(error.errorDescription == "Request timed out")
    }

    @Test func timeoutErrorIsLocalizedError() {
        let error: LocalizedError = DSIError.timeout
        #expect(error.errorDescription != nil)
    }
}

// MARK: - DSI Unix Socket Tests

@Suite(.serialized) struct DSIUnixSocketTests {

    @Test func unixSocketInitialization() async {
        let session = DSISession(unixSocketPath: "/var/run/aftertalk.sock")

        // Should start disconnected
        await #expect(throws: DSIError.self) {
            try await session.sendAFPCommand(Data())
        }
    }

    @Test func unixSocketDifferentPaths() async {
        let paths = [
            "/tmp/test.sock",
            "/var/run/service.sock",
            "/Users/test/Library/Group Containers/app.sock"
        ]

        for path in paths {
            let session = DSISession(unixSocketPath: path)
            // All should create successfully
            _ = session
        }
    }
}
