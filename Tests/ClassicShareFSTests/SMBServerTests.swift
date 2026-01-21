// SMBServerTests.swift
// Integration tests for SMB3 server implementation

import XCTest
import Foundation
import NIOCore
import NIOPosix
@testable import SMBServer

final class SMBServerTests: XCTestCase {

    // MARK: - Test Cases

    func testServerStarts() async throws {
        // Start server with in-memory backend
        let server = SMBTCPServer(host: "127.0.0.1", port: 0)
        await server.setBackend(MemoryBackend())
        let port = try await server.start()

        XCTAssertGreaterThan(port, 0)
        let isRunning = await server.isRunning
        XCTAssertTrue(isRunning)

        try await server.stop()
    }

    func testNegotiate() async throws {
        // Start server
        let server = SMBTCPServer(host: "127.0.0.1", port: 0)
        await server.setBackend(MemoryBackend())
        let port = try await server.start()
        defer {
            Task { try await server.stop() }
        }

        // Connect via raw socket
        let socket = try createSocket()
        defer { close(socket) }

        try connectSocket(socket, host: "127.0.0.1", port: port)

        // Build and send NEGOTIATE request
        let negotiateRequest = buildNegotiateRequestBytes()
        let framedRequest = frameMessage(negotiateRequest)
        try sendData(socket, data: framedRequest)

        // Receive response
        let response = try receiveResponse(socket)

        // Verify response header
        XCTAssertGreaterThanOrEqual(response.count, 64, "Response too short for SMB2 header")

        // Check protocol magic (bytes 0-3)
        XCTAssertEqual(response[0], 0xFE, "Invalid magic byte 0")
        XCTAssertEqual(response[1], 0x53, "Invalid magic byte 1 (S)")
        XCTAssertEqual(response[2], 0x4D, "Invalid magic byte 2 (M)")
        XCTAssertEqual(response[3], 0x42, "Invalid magic byte 3 (B)")

        // Check command (bytes 12-13) - should be 0x0000 for NEGOTIATE
        let command = UInt16(response[12]) | (UInt16(response[13]) << 8)
        XCTAssertEqual(command, 0x0000, "Command should be NEGOTIATE")

        // Check status (bytes 8-11) - should be 0 for success
        let status = readUInt32(from: response, at: 8)
        XCTAssertEqual(status, 0, "Status should be SUCCESS (0)")

        // Check flags (bytes 16-19) contain server-to-client (0x01)
        let flags = readUInt32(from: response, at: 16)
        XCTAssertTrue((flags & 0x01) != 0, "Server-to-client flag should be set")
    }

    func testFullNegotiateAndSessionSetup() async throws {
        // Start server
        let server = SMBTCPServer(host: "127.0.0.1", port: 0)
        await server.setBackend(MemoryBackend())
        let port = try await server.start()
        defer {
            Task { try await server.stop() }
        }

        // Connect via raw socket
        let socket = try createSocket()
        defer { close(socket) }

        try connectSocket(socket, host: "127.0.0.1", port: port)

        // Step 1: Send NEGOTIATE
        let negotiateRequest = buildNegotiateRequestBytes()
        try sendData(socket, data: frameMessage(negotiateRequest))

        let negotiateResponse = try receiveResponse(socket)

        // Verify NEGOTIATE response
        XCTAssertGreaterThanOrEqual(negotiateResponse.count, 65, "NEGOTIATE response too short")
        let negoStatus = readUInt32(from: negotiateResponse, at: 8)
        XCTAssertEqual(negoStatus, 0, "NEGOTIATE status should be SUCCESS")

        // Step 2: Send SESSION_SETUP
        let sessionRequest = buildSessionSetupRequestBytes(messageId: 1)
        try sendData(socket, data: frameMessage(sessionRequest))

        let sessionResponse = try receiveResponse(socket)

        // Verify SESSION_SETUP response
        XCTAssertGreaterThanOrEqual(sessionResponse.count, 64, "SESSION_SETUP response too short")

        // Session ID should be non-zero (bytes 40-47)
        let sessionId = readUInt64(from: sessionResponse, at: 40)
        XCTAssertGreaterThan(sessionId, 0, "Session ID should be non-zero")

        // Status should be success
        let sessionStatus = readUInt32(from: sessionResponse, at: 8)
        XCTAssertEqual(sessionStatus, 0, "SESSION_SETUP status should be SUCCESS")
    }

    // MARK: - Socket Helpers

    private func createSocket() throws -> Int32 {
        #if os(Linux)
        let sock = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        if sock < 0 {
            throw NSError(domain: "Socket", code: Int(sock), userInfo: [NSLocalizedDescriptionKey: "Failed to create socket"])
        }
        return sock
    }

    private func connectSocket(_ sock: Int32, host: String, port: UInt16) throws {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connect(sock, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if result < 0 {
            throw NSError(domain: "Socket", code: Int(result), userInfo: [NSLocalizedDescriptionKey: "Failed to connect"])
        }
    }

    private func sendData(_ sock: Int32, data: Data) throws {
        let sent = data.withUnsafeBytes { ptr in
            send(sock, ptr.baseAddress, data.count, 0)
        }
        if sent < 0 {
            throw NSError(domain: "Socket", code: Int(sent), userInfo: [NSLocalizedDescriptionKey: "Failed to send data"])
        }
    }

    private func receiveResponse(_ sock: Int32) throws -> Data {
        // Set receive timeout
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        #if os(Linux)
        let waitAllFlag = Int32(MSG_WAITALL)
        #else
        let waitAllFlag = MSG_WAITALL
        #endif

        // Read NetBIOS header (4 bytes)
        var header = [UInt8](repeating: 0, count: 4)
        var received = recv(sock, &header, 4, waitAllFlag)
        if received < 4 {
            throw NSError(domain: "Socket", code: Int(received), userInfo: [NSLocalizedDescriptionKey: "Failed to receive header"])
        }

        // Parse length from NetBIOS header (bytes 1-3, big-endian)
        let length = (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])

        // Read SMB2 message
        var payload = [UInt8](repeating: 0, count: length)
        received = recv(sock, &payload, length, waitAllFlag)
        if received < length {
            throw NSError(domain: "Socket", code: Int(received), userInfo: [NSLocalizedDescriptionKey: "Failed to receive payload"])
        }

        return Data(payload)
    }

    // MARK: - Message Building

    private func frameMessage(_ data: Data) -> Data {
        var framed = Data()
        framed.append(0x00) // Session message type
        let length = UInt32(data.count)
        framed.append(UInt8((length >> 16) & 0xFF))
        framed.append(UInt8((length >> 8) & 0xFF))
        framed.append(UInt8(length & 0xFF))
        framed.append(data)
        return framed
    }

    private func buildNegotiateRequestBytes() -> Data {
        var data = Data()

        // SMB2 Header (64 bytes)
        data.append(contentsOf: [0xFE, 0x53, 0x4D, 0x42])  // Magic
        data.append(contentsOf: [0x40, 0x00])              // Structure size (64)
        data.append(contentsOf: [0x01, 0x00])              // Credit charge (1)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Status
        data.append(contentsOf: [0x00, 0x00])              // Command (0 = NEGOTIATE)
        data.append(contentsOf: [0x01, 0x00])              // Credits requested (1)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Flags
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Next command
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])  // Message ID (0)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Reserved
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Tree ID
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])  // Session ID
        data.append(contentsOf: [UInt8](repeating: 0, count: 16))  // Signature

        // NEGOTIATE Request (36 bytes minimum)
        data.append(contentsOf: [0x24, 0x00])              // Structure size (36)
        data.append(contentsOf: [0x02, 0x00])              // Dialect count (2)
        data.append(contentsOf: [0x01, 0x00])              // Security mode (signing enabled)
        data.append(contentsOf: [0x00, 0x00])              // Reserved
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Capabilities
        // Client GUID (16 bytes)
        data.append(contentsOf: [UInt8](repeating: 0xAB, count: 16))
        // Negotiate context offset/count/reserved (8 bytes)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Context offset
        data.append(contentsOf: [0x00, 0x00])              // Context count
        data.append(contentsOf: [0x00, 0x00])              // Reserved2
        // Dialects
        data.append(contentsOf: [0x02, 0x02])              // SMB 2.0.2
        data.append(contentsOf: [0x10, 0x02])              // SMB 2.1

        return data
    }

    private func buildSessionSetupRequestBytes(messageId: UInt64) -> Data {
        var data = Data()

        // SMB2 Header (64 bytes)
        data.append(contentsOf: [0xFE, 0x53, 0x4D, 0x42])  // Magic
        data.append(contentsOf: [0x40, 0x00])              // Structure size (64)
        data.append(contentsOf: [0x01, 0x00])              // Credit charge (1)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Status
        data.append(contentsOf: [0x01, 0x00])              // Command (1 = SESSION_SETUP)
        data.append(contentsOf: [0x01, 0x00])              // Credits requested (1)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Flags
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Next command
        // Message ID (8 bytes, little-endian)
        for i in 0..<8 {
            data.append(UInt8((messageId >> (i * 8)) & 0xFF))
        }
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Reserved
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Tree ID
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])  // Session ID
        data.append(contentsOf: [UInt8](repeating: 0, count: 16))  // Signature

        // SESSION_SETUP Request (25 bytes)
        data.append(contentsOf: [0x19, 0x00])              // Structure size (25)
        data.append(0x00)                                   // Flags
        data.append(contentsOf: [0x01, 0x00])              // Security mode (signing enabled)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Capabilities
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Channel
        data.append(contentsOf: [0x58, 0x00])              // Security buffer offset (88)
        data.append(contentsOf: [0x00, 0x00])              // Security buffer length (0 for guest)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])  // Previous session ID

        return data
    }

    // MARK: - Data Reading Helpers

    private func readUInt32(from data: Data, at offset: Int) -> UInt32 {
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1])
        let b2 = UInt32(data[offset + 2])
        let b3 = UInt32(data[offset + 3])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    private func readUInt64(from data: Data, at offset: Int) -> UInt64 {
        var result: UInt64 = 0
        for i in 0..<8 {
            result |= UInt64(data[offset + i]) << (i * 8)
        }
        return result
    }
}
