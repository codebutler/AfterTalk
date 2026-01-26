// SMBServerTests.swift
// Integration tests for SMB3 server implementation

import XCTest
import Foundation
import NIOCore
import NIOPosix
@testable import SMBServer

// MARK: - SMB Test Client Helper

/// Helper class for building and sending SMB2 requests
class SMB2TestClient {
    private let socket: Int32
    private var messageId: UInt64 = 0
    private var sessionId: UInt64 = 0
    private var treeId: UInt32 = 0

    init(socket: Int32) {
        self.socket = socket
    }

    // MARK: - Protocol Operations

    func negotiate() throws -> SMB2Response {
        let request = buildNegotiateRequest()
        return try sendAndReceive(request)
    }

    func sessionSetup() throws -> SMB2Response {
        let request = buildSessionSetupRequest()
        let response = try sendAndReceive(request)
        if response.status == 0 {
            sessionId = response.sessionId
        }
        return response
    }

    func treeConnect(shareName: String) throws -> SMB2Response {
        let request = buildTreeConnectRequest(shareName: shareName)
        let response = try sendAndReceive(request)
        if response.status == 0 {
            treeId = response.treeId
        }
        return response
    }

    func create(path: String, disposition: UInt32 = 1, directory: Bool = false, desiredAccess: UInt32 = 0x001F01FF) throws -> SMB2Response {
        let request = buildCreateRequest(path: path, disposition: disposition, directory: directory, desiredAccess: desiredAccess)
        return try sendAndReceive(request)
    }

    func read(fileId: Data, offset: UInt64, length: UInt32) throws -> SMB2Response {
        let request = buildReadRequest(fileId: fileId, offset: offset, length: length)
        return try sendAndReceive(request)
    }

    func write(fileId: Data, offset: UInt64, data: Data) throws -> SMB2Response {
        let request = buildWriteRequest(fileId: fileId, offset: offset, data: data)
        return try sendAndReceive(request)
    }

    func close(fileId: Data) throws -> SMB2Response {
        let request = buildCloseRequest(fileId: fileId)
        return try sendAndReceive(request)
    }

    func queryDirectory(fileId: Data, pattern: String = "*") throws -> SMB2Response {
        let request = buildQueryDirectoryRequest(fileId: fileId, pattern: pattern)
        return try sendAndReceive(request)
    }

    func treeDisconnect() throws -> SMB2Response {
        let request = buildTreeDisconnectRequest()
        let response = try sendAndReceive(request)
        if response.status == 0 {
            treeId = 0
        }
        return response
    }

    func logoff() throws -> SMB2Response {
        let request = buildLogoffRequest()
        let response = try sendAndReceive(request)
        if response.status == 0 {
            sessionId = 0
        }
        return response
    }

    // MARK: - Request Builders

    private func buildHeader(command: UInt16, extraFlags: UInt32 = 0) -> Data {
        var data = Data()
        data.append(contentsOf: [0xFE, 0x53, 0x4D, 0x42])  // Magic
        data.append(contentsOf: [0x40, 0x00])              // Structure size (64)
        data.append(contentsOf: [0x01, 0x00])              // Credit charge (1)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Status
        data.appendUInt16LE(command)                       // Command
        data.append(contentsOf: [0x1F, 0x00])              // Credits requested (31)
        data.appendUInt32LE(extraFlags)                    // Flags
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Next command
        data.appendUInt64LE(messageId)                     // Message ID
        messageId += 1
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Reserved
        data.appendUInt32LE(treeId)                        // Tree ID
        data.appendUInt64LE(sessionId)                     // Session ID
        data.append(contentsOf: [UInt8](repeating: 0, count: 16))  // Signature
        return data
    }

    private func buildNegotiateRequest() -> Data {
        var data = buildHeader(command: 0x0000)  // NEGOTIATE

        // NEGOTIATE Request
        data.append(contentsOf: [0x24, 0x00])              // Structure size (36)
        data.append(contentsOf: [0x02, 0x00])              // Dialect count (2)
        data.append(contentsOf: [0x01, 0x00])              // Security mode
        data.append(contentsOf: [0x00, 0x00])              // Reserved
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Capabilities
        data.append(contentsOf: [UInt8](repeating: 0xAB, count: 16))  // Client GUID
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Context offset
        data.append(contentsOf: [0x00, 0x00])              // Context count
        data.append(contentsOf: [0x00, 0x00])              // Reserved2
        data.append(contentsOf: [0x02, 0x02])              // SMB 2.0.2
        data.append(contentsOf: [0x10, 0x02])              // SMB 2.1

        return data
    }

    private func buildSessionSetupRequest() -> Data {
        var data = buildHeader(command: 0x0001)  // SESSION_SETUP

        data.append(contentsOf: [0x19, 0x00])              // Structure size (25)
        data.append(0x00)                                   // Flags
        data.append(contentsOf: [0x01, 0x00])              // Security mode
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Capabilities
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Channel
        data.append(contentsOf: [0x58, 0x00])              // Security buffer offset
        data.append(contentsOf: [0x00, 0x00])              // Security buffer length
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])  // Previous session ID

        return data
    }

    private func buildTreeConnectRequest(shareName: String) -> Data {
        var data = buildHeader(command: 0x0003)  // TREE_CONNECT

        let path = "\\\\127.0.0.1\\\(shareName)"
        let pathData = path.data(using: .utf16LittleEndian)!

        data.append(contentsOf: [0x09, 0x00])              // Structure size (9)
        data.append(contentsOf: [0x00, 0x00])              // Reserved/Flags
        data.appendUInt16LE(UInt16(64 + 8))                // Path offset (header + struct before path)
        data.appendUInt16LE(UInt16(pathData.count))        // Path length
        data.append(pathData)

        return data
    }

    private func buildCreateRequest(path: String, disposition: UInt32, directory: Bool, desiredAccess: UInt32) -> Data {
        var data = buildHeader(command: 0x0005)  // CREATE

        let pathData = path.data(using: .utf16LittleEndian) ?? Data()
        let nameOffset: UInt16 = 64 + 56  // Header + CREATE request struct (before variable part)

        // CREATE Request (57 bytes fixed)
        data.append(contentsOf: [0x39, 0x00])              // Structure size (57)
        data.append(0x00)                                   // Security flags
        data.append(0x00)                                   // Requested oplock level
        data.appendUInt32LE(0x00000000)                    // Impersonation level
        data.appendUInt64LE(0)                             // SMB create flags
        data.appendUInt64LE(0)                             // Reserved
        data.appendUInt32LE(desiredAccess)                 // Desired access
        let fileAttrs: UInt32 = directory ? 0x10 : 0x80    // Directory or normal
        data.appendUInt32LE(fileAttrs)                     // File attributes
        data.appendUInt32LE(0x07)                          // Share access (read|write|delete)
        data.appendUInt32LE(disposition)                   // Create disposition
        let createOpts: UInt32 = directory ? 0x01 : 0x40   // Directory or non-directory
        data.appendUInt32LE(createOpts)                    // Create options
        data.appendUInt16LE(nameOffset)                    // Name offset
        data.appendUInt16LE(UInt16(pathData.count))        // Name length
        data.appendUInt32LE(0)                             // Create contexts offset
        data.appendUInt32LE(0)                             // Create contexts length
        data.append(pathData)                               // File name

        return data
    }

    private func buildReadRequest(fileId: Data, offset: UInt64, length: UInt32) -> Data {
        var data = buildHeader(command: 0x0008)  // READ

        data.append(contentsOf: [0x31, 0x00])              // Structure size (49)
        data.append(0x00)                                   // Padding
        data.append(0x00)                                   // Flags
        data.appendUInt32LE(length)                        // Read length
        data.appendUInt64LE(offset)                        // Offset
        data.append(fileId)                                 // File ID (16 bytes)
        data.appendUInt32LE(1)                             // Minimum count
        data.appendUInt32LE(0)                             // Channel
        data.appendUInt32LE(0)                             // Remaining bytes
        data.append(contentsOf: [0x00, 0x00])              // Read channel info offset
        data.append(contentsOf: [0x00, 0x00])              // Read channel info length

        return data
    }

    private func buildWriteRequest(fileId: Data, offset: UInt64, data writeData: Data) -> Data {
        var data = buildHeader(command: 0x0009)  // WRITE

        let dataOffset: UInt16 = 64 + 48  // Header + WRITE request struct

        data.append(contentsOf: [0x31, 0x00])              // Structure size (49)
        data.appendUInt16LE(dataOffset)                    // Data offset
        data.appendUInt32LE(UInt32(writeData.count))       // Write length
        data.appendUInt64LE(offset)                        // Offset
        data.append(fileId)                                 // File ID (16 bytes)
        data.appendUInt32LE(0)                             // Channel
        data.appendUInt32LE(0)                             // Remaining bytes
        data.append(contentsOf: [0x00, 0x00])              // Write channel info offset
        data.append(contentsOf: [0x00, 0x00])              // Write channel info length
        data.appendUInt32LE(0)                             // Flags
        data.append(writeData)                              // Data

        return data
    }

    private func buildCloseRequest(fileId: Data) -> Data {
        var data = buildHeader(command: 0x0006)  // CLOSE

        data.append(contentsOf: [0x18, 0x00])              // Structure size (24)
        data.append(contentsOf: [0x00, 0x00])              // Flags
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Reserved
        data.append(fileId)                                 // File ID (16 bytes)

        return data
    }

    private func buildQueryDirectoryRequest(fileId: Data, pattern: String) -> Data {
        var data = buildHeader(command: 0x000E)  // QUERY_DIRECTORY

        let patternData = pattern.data(using: .utf16LittleEndian) ?? Data()
        let patternOffset: UInt16 = 64 + 32  // Header + fixed request

        data.append(contentsOf: [0x21, 0x00])              // Structure size (33)
        data.append(0x25)                                   // FileInformationClass (FileBothDirectoryInformation)
        data.append(0x00)                                   // Flags
        data.appendUInt32LE(0)                             // File index
        data.append(fileId)                                 // File ID (16 bytes)
        data.appendUInt16LE(patternOffset)                 // File name offset
        data.appendUInt16LE(UInt16(patternData.count))     // File name length
        data.appendUInt32LE(65536)                         // Output buffer length
        data.append(patternData)

        return data
    }

    private func buildTreeDisconnectRequest() -> Data {
        var data = buildHeader(command: 0x0004)  // TREE_DISCONNECT
        data.append(contentsOf: [0x04, 0x00])              // Structure size (4)
        data.append(contentsOf: [0x00, 0x00])              // Reserved
        return data
    }

    private func buildLogoffRequest() -> Data {
        var data = buildHeader(command: 0x0002)  // LOGOFF
        data.append(contentsOf: [0x04, 0x00])              // Structure size (4)
        data.append(contentsOf: [0x00, 0x00])              // Reserved
        return data
    }

    // MARK: - Communication

    private func sendAndReceive(_ request: Data) throws -> SMB2Response {
        // Frame with NetBIOS header
        var framed = Data()
        framed.append(0x00)
        let length = UInt32(request.count)
        framed.append(UInt8((length >> 16) & 0xFF))
        framed.append(UInt8((length >> 8) & 0xFF))
        framed.append(UInt8(length & 0xFF))
        framed.append(request)

        // Send
        let sent = framed.withUnsafeBytes { ptr in
            send(socket, ptr.baseAddress, framed.count, 0)
        }
        if sent < 0 {
            throw NSError(domain: "SMB2", code: -1, userInfo: [NSLocalizedDescriptionKey: "Send failed"])
        }

        // Set receive timeout
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        #if os(Linux)
        let waitAllFlag = Int32(MSG_WAITALL)
        #else
        let waitAllFlag = MSG_WAITALL
        #endif

        // Read NetBIOS header
        var header = [UInt8](repeating: 0, count: 4)
        var received = recv(socket, &header, 4, waitAllFlag)
        if received < 4 {
            throw NSError(domain: "SMB2", code: -2, userInfo: [NSLocalizedDescriptionKey: "Receive header failed"])
        }

        let responseLength = (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
        var payload = [UInt8](repeating: 0, count: responseLength)
        received = recv(socket, &payload, responseLength, waitAllFlag)
        if received < responseLength {
            throw NSError(domain: "SMB2", code: -3, userInfo: [NSLocalizedDescriptionKey: "Receive payload failed"])
        }

        return SMB2Response(data: Data(payload))
    }
}

// MARK: - SMB2 Response Parser

struct SMB2Response {
    let data: Data
    let status: UInt32
    let command: UInt16
    let sessionId: UInt64
    let treeId: UInt32

    init(data: Data) {
        self.data = data
        self.status = data.readUInt32LE(at: 8)
        self.command = data.readUInt16LE(at: 12)
        self.sessionId = data.readUInt64LE(at: 40)
        self.treeId = data.readUInt32LE(at: 36)
    }

    var isSuccess: Bool { status == 0 }

    /// Extract File ID from CREATE response (starts at offset 64 + 66 = 130, but body starts at 64)
    var fileId: Data? {
        guard data.count >= 64 + 80 else { return nil }
        return data.subdata(in: (64 + 64)..<(64 + 80))  // 16-byte file ID
    }

    /// Extract read data from READ response
    var readData: Data? {
        guard data.count > 64 + 16 else { return nil }
        let dataOffset = Int(data.readUInt8(at: 64 + 2))
        let dataLength = Int(data.readUInt32LE(at: 64 + 4))
        guard data.count >= dataOffset + dataLength else { return nil }
        return data.subdata(in: dataOffset..<(dataOffset + dataLength))
    }

    /// Extract write count from WRITE response
    var writeCount: UInt32? {
        guard data.count >= 64 + 8 else { return nil }
        return data.readUInt32LE(at: 64 + 4)
    }
}

// MARK: - Data Extensions

extension Data {
    mutating func appendUInt16LE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }

    mutating func appendUInt64LE(_ value: UInt64) {
        for i in 0..<8 {
            append(UInt8((value >> (i * 8)) & 0xFF))
        }
    }

    func readUInt8(at offset: Int) -> UInt8 {
        return self[offset]
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        let b0 = UInt32(self[offset])
        let b1 = UInt32(self[offset + 1])
        let b2 = UInt32(self[offset + 2])
        let b3 = UInt32(self[offset + 3])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        var result: UInt64 = 0
        for i in 0..<8 {
            result |= UInt64(self[offset + i]) << (i * 8)
        }
        return result
    }
}

// MARK: - Test Cases

final class SMBServerTests: XCTestCase {

    // MARK: - Basic Protocol Tests

    func testServerStarts() async throws {
        let server = SMBTCPServer(host: "127.0.0.1", port: 0)
        await server.setBackend(MemoryBackend())
        let port = try await server.start()

        XCTAssertGreaterThan(port, 0)
        let isRunning = await server.isRunning
        XCTAssertTrue(isRunning)

        try await server.stop()
    }

    func testNegotiate() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        let response = try client.negotiate()
        XCTAssertTrue(response.isSuccess, "NEGOTIATE should succeed")
        XCTAssertEqual(response.command, 0x0000)
    }

    func testSessionSetup() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        _ = try client.negotiate()
        let response = try client.sessionSetup()
        XCTAssertTrue(response.isSuccess, "SESSION_SETUP should succeed")
        XCTAssertGreaterThan(response.sessionId, 0)
    }

    func testTreeConnect() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        _ = try client.negotiate()
        _ = try client.sessionSetup()
        let response = try client.treeConnect(shareName: "share")
        XCTAssertTrue(response.isSuccess, "TREE_CONNECT should succeed")
        XCTAssertGreaterThan(response.treeId, 0)
    }

    // MARK: - File Operation Tests

    func testCreateAndCloseFile() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        try await establishSession(client)

        // Create file
        let createResponse = try client.create(path: "test.txt", disposition: 2)  // FILE_CREATE
        XCTAssertTrue(createResponse.isSuccess, "CREATE should succeed, got status: \(String(format: "0x%08X", createResponse.status))")

        guard let fileId = createResponse.fileId else {
            XCTFail("CREATE should return file ID")
            return
        }

        // Close file
        let closeResponse = try client.close(fileId: fileId)
        XCTAssertTrue(closeResponse.isSuccess, "CLOSE should succeed")
    }

    func testWriteAndReadFile() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        try await establishSession(client)

        // Create file
        let createResponse = try client.create(path: "test.txt", disposition: 2)  // FILE_CREATE
        XCTAssertTrue(createResponse.isSuccess, "CREATE should succeed")

        guard let fileId = createResponse.fileId else {
            XCTFail("CREATE should return file ID")
            return
        }

        // Write data
        let testData = "Hello, SMB3 World!".data(using: .utf8)!
        let writeResponse = try client.write(fileId: fileId, offset: 0, data: testData)
        XCTAssertTrue(writeResponse.isSuccess, "WRITE should succeed, got status: \(String(format: "0x%08X", writeResponse.status))")
        XCTAssertEqual(writeResponse.writeCount, UInt32(testData.count))

        // Close and reopen to ensure data is persisted
        _ = try client.close(fileId: fileId)

        let reopenResponse = try client.create(path: "test.txt", disposition: 1)  // FILE_OPEN
        XCTAssertTrue(reopenResponse.isSuccess, "Reopen should succeed")

        guard let reopenedFileId = reopenResponse.fileId else {
            XCTFail("Reopen should return file ID")
            return
        }

        // Read data back
        let readResponse = try client.read(fileId: reopenedFileId, offset: 0, length: 1024)
        XCTAssertTrue(readResponse.isSuccess, "READ should succeed, got status: \(String(format: "0x%08X", readResponse.status))")

        guard let readData = readResponse.readData else {
            XCTFail("READ should return data")
            return
        }

        XCTAssertEqual(readData, testData, "Read data should match written data")

        _ = try client.close(fileId: reopenedFileId)
    }

    func testCreateDirectory() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        try await establishSession(client)

        // Create directory
        let createResponse = try client.create(path: "testdir", disposition: 2, directory: true)
        XCTAssertTrue(createResponse.isSuccess, "CREATE directory should succeed, got status: \(String(format: "0x%08X", createResponse.status))")

        guard let dirId = createResponse.fileId else {
            XCTFail("CREATE should return directory ID")
            return
        }

        _ = try client.close(fileId: dirId)
    }

    func testQueryDirectory() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        try await establishSession(client)

        // Create some test files
        for name in ["file1.txt", "file2.txt", "document.doc"] {
            let createResp = try client.create(path: name, disposition: 2)
            XCTAssertTrue(createResp.isSuccess, "CREATE \(name) should succeed")
            if let fid = createResp.fileId {
                _ = try client.close(fileId: fid)
            }
        }

        // Open root directory for query
        let dirResponse = try client.create(path: "", disposition: 1, directory: true)  // Open root
        XCTAssertTrue(dirResponse.isSuccess, "Open root directory should succeed")

        guard let dirId = dirResponse.fileId else {
            XCTFail("Should get directory file ID")
            return
        }

        // Query directory
        let queryResponse = try client.queryDirectory(fileId: dirId, pattern: "*")
        XCTAssertTrue(queryResponse.isSuccess, "QUERY_DIRECTORY should succeed, got status: \(String(format: "0x%08X", queryResponse.status))")

        _ = try client.close(fileId: dirId)
    }

    func testLargeFileReadWrite() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        try await establishSession(client)

        // Create file
        let createResponse = try client.create(path: "largefile.bin", disposition: 2)
        XCTAssertTrue(createResponse.isSuccess, "CREATE should succeed")

        guard let fileId = createResponse.fileId else {
            XCTFail("CREATE should return file ID")
            return
        }

        // Write 64KB of data
        let largeData = Data(repeating: 0xAB, count: 65536)
        let writeResponse = try client.write(fileId: fileId, offset: 0, data: largeData)
        XCTAssertTrue(writeResponse.isSuccess, "WRITE should succeed")
        XCTAssertEqual(writeResponse.writeCount, UInt32(largeData.count))

        // Read it back
        let readResponse = try client.read(fileId: fileId, offset: 0, length: 65536)
        XCTAssertTrue(readResponse.isSuccess, "READ should succeed")

        guard let readData = readResponse.readData else {
            XCTFail("READ should return data")
            return
        }

        XCTAssertEqual(readData.count, largeData.count)
        XCTAssertEqual(readData, largeData)

        _ = try client.close(fileId: fileId)
    }

    func testTreeDisconnect() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        try await establishSession(client)

        let disconnectResponse = try client.treeDisconnect()
        XCTAssertTrue(disconnectResponse.isSuccess, "TREE_DISCONNECT should succeed")
    }

    func testLogoff() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        _ = try client.negotiate()
        _ = try client.sessionSetup()

        let logoffResponse = try client.logoff()
        XCTAssertTrue(logoffResponse.isSuccess, "LOGOFF should succeed")
    }

    // MARK: - Error Handling Tests

    func testOpenNonexistentFile() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        try await establishSession(client)

        // Try to open a file that doesn't exist
        let createResponse = try client.create(path: "nonexistent.txt", disposition: 1)  // FILE_OPEN
        XCTAssertFalse(createResponse.isSuccess, "Opening nonexistent file should fail")
        XCTAssertEqual(createResponse.status, 0xC0000034, "Should return STATUS_OBJECT_NAME_NOT_FOUND")
    }

    func testCreateExistingFile() async throws {
        let (server, client) = try await setupServerAndClient()
        defer { cleanupServerAndClient(server: server, client: client) }

        try await establishSession(client)

        // Create file
        let createResponse = try client.create(path: "existing.txt", disposition: 2)  // FILE_CREATE
        XCTAssertTrue(createResponse.isSuccess)
        if let fid = createResponse.fileId {
            _ = try client.close(fileId: fid)
        }

        // Try to create again with FILE_CREATE (should fail)
        let createAgainResponse = try client.create(path: "existing.txt", disposition: 2)
        XCTAssertFalse(createAgainResponse.isSuccess, "Creating existing file with FILE_CREATE should fail")
        XCTAssertEqual(createAgainResponse.status, 0xC0000035, "Should return STATUS_OBJECT_NAME_COLLISION")
    }

    // MARK: - Classic Mac Metadata Tests

    func testFinderInfoTypeCreator() async throws {
        // Test type/creator codes with MemoryBackend directly
        let backend = MemoryBackend()

        // Create a mock tree connection
        let tree = SMBTreeConnection(
            treeId: 1,
            shareName: "test",
            sessionId: 1,
            shareType: .disk
        )

        // Create a test file
        _ = try await backend.create(
            path: "document.txt",
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Set Finder Info with type 'TEXT' and creator 'ttxt' (SimpleText)
        let textType: UInt32 = 0x54455854     // 'TEXT'
        let simpleTextCreator: UInt32 = 0x74747874  // 'ttxt'

        try await backend.setFinderInfo(
            path: "document.txt",
            typeCode: textType,
            creatorCode: simpleTextCreator,
            tree: tree
        )

        // Retrieve and verify
        let finderInfo = try await backend.getFinderInfo(path: "document.txt", tree: tree)
        XCTAssertNotNil(finderInfo)
        XCTAssertEqual(finderInfo?.typeCode, textType, "Type code should be TEXT")
        XCTAssertEqual(finderInfo?.creatorCode, simpleTextCreator, "Creator code should be ttxt")
    }

    func testExtendedAttributes() async throws {
        let backend = MemoryBackend()

        let tree = SMBTreeConnection(
            treeId: 1,
            shareName: "test",
            sessionId: 1,
            shareType: .disk
        )

        // Create a test file
        _ = try await backend.create(
            path: "test.txt",
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Set an extended attribute
        let testData = "Custom metadata value".data(using: .utf8)!
        try await backend.setExtendedAttribute(
            path: "test.txt",
            name: "com.example.custom",
            value: testData,
            tree: tree
        )

        // Read it back
        let retrieved = try await backend.getExtendedAttribute(
            path: "test.txt",
            name: "com.example.custom",
            tree: tree
        )
        XCTAssertEqual(retrieved, testData)

        // List attributes
        let attrNames = try await backend.listExtendedAttributes(path: "test.txt", tree: tree)
        XCTAssertTrue(attrNames.contains("com.example.custom"))
    }

    func testResourceFork() async throws {
        let backend = MemoryBackend()

        let tree = SMBTreeConnection(
            treeId: 1,
            shareName: "test",
            sessionId: 1,
            shareType: .disk
        )

        // Create a test file
        _ = try await backend.create(
            path: "app.bin",
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Write main data fork
        let dataFork = "Main file content".data(using: .utf8)!
        _ = try await backend.write(path: "app.bin", offset: 0, data: dataFork, tree: tree)

        // Write resource fork
        let resourceFork = Data([0x00, 0x00, 0x01, 0x00,  // Resource data offset
                                  0x00, 0x00, 0x01, 0x00,  // Resource map offset
                                  0x00, 0x00, 0x00, 0x10,  // Resource data length
                                  0x00, 0x00, 0x00, 0x1E]) // Resource map length
        _ = try await backend.writeStream(
            path: "app.bin",
            streamName: ClassicMacAttribute.resourceForkStream,
            offset: 0,
            data: resourceFork,
            tree: tree
        )

        // Read resource fork back
        let readRsrc = try await backend.readStream(
            path: "app.bin",
            streamName: ClassicMacAttribute.resourceForkStream,
            offset: 0,
            length: 1024,
            tree: tree
        )
        XCTAssertEqual(readRsrc, resourceFork, "Resource fork should match")

        // Verify main data fork is unaffected
        let readData = try await backend.read(path: "app.bin", offset: 0, length: 1024, tree: tree)
        XCTAssertEqual(readData, dataFork, "Data fork should be unchanged")

        // Get stream info
        let streams = try await backend.getStreamInfo(path: "app.bin", tree: tree)
        XCTAssertEqual(streams.count, 2, "Should have 2 streams (data + resource)")

        // Check stream names
        let streamNames = streams.map { $0.name }
        XCTAssertTrue(streamNames.contains("::$DATA"), "Should have main data stream")
        XCTAssertTrue(streamNames.contains(where: { $0.contains(ClassicMacAttribute.resourceForkStream) }), "Should have resource fork stream")
    }

    func testFinderInfoWithFlags() async throws {
        let backend = MemoryBackend()

        let tree = SMBTreeConnection(
            treeId: 1,
            shareName: "test",
            sessionId: 1,
            shareType: .disk
        )

        _ = try await backend.create(
            path: "invisible.txt",
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Set Finder Info with invisible flag (0x4000)
        let textType: UInt32 = 0x54455854     // 'TEXT'
        let creator: UInt32 = 0x3F3F3F3F      // '????'
        let invisibleFlag: UInt16 = 0x4000

        try await backend.setFinderInfo(
            path: "invisible.txt",
            typeCode: textType,
            creatorCode: creator,
            finderFlags: invisibleFlag,
            tree: tree
        )

        let finderInfo = try await backend.getFinderInfo(path: "invisible.txt", tree: tree)
        XCTAssertNotNil(finderInfo)
        XCTAssertEqual(finderInfo?.flags, invisibleFlag, "Invisible flag should be set")
    }

    func testCommonTypeCreatorCodes() async throws {
        // Test various common type/creator combinations
        let backend = MemoryBackend()

        let tree = SMBTreeConnection(
            treeId: 1,
            shareName: "test",
            sessionId: 1,
            shareType: .disk
        )

        struct FileTestCase {
            let filename: String
            let typeCode: UInt32
            let creatorCode: UInt32
            let description: String
        }

        let testCases: [FileTestCase] = [
            FileTestCase(filename: "document.txt", typeCode: 0x54455854, creatorCode: 0x74747874, description: "TEXT/ttxt (SimpleText)"),
            FileTestCase(filename: "app.bin", typeCode: 0x4150504C, creatorCode: 0x3F3F3F3F, description: "APPL/???? (Application)"),
            FileTestCase(filename: "image.jpg", typeCode: 0x4A504547, creatorCode: 0x6F676C65, description: "JPEG/ogle (Preview)"),
        ]

        for testCase in testCases {
            _ = try await backend.create(
                path: SMBPath(testCase.filename),
                disposition: .create,
                isDirectory: false,
                tree: tree
            )

            try await backend.setFinderInfo(
                path: testCase.filename,
                typeCode: testCase.typeCode,
                creatorCode: testCase.creatorCode,
                tree: tree
            )

            let info = try await backend.getFinderInfo(path: testCase.filename, tree: tree)
            XCTAssertNotNil(info, "\(testCase.description) should have Finder Info")
            XCTAssertEqual(info?.typeCode, testCase.typeCode, "\(testCase.description) type code mismatch")
            XCTAssertEqual(info?.creatorCode, testCase.creatorCode, "\(testCase.description) creator code mismatch")
        }
    }

    // MARK: - Helper Methods

    private func setupServerAndClient() async throws -> (SMBTCPServer, SMB2TestClient) {
        let server = SMBTCPServer(host: "127.0.0.1", port: 0)
        await server.setBackend(MemoryBackend())
        let port = try await server.start()

        #if os(Linux)
        let sock = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        #endif

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connect(sock, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if result < 0 {
            try await server.stop()
            throw NSError(domain: "Socket", code: Int(result))
        }

        return (server, SMB2TestClient(socket: sock))
    }

    private func cleanupServerAndClient(server: SMBTCPServer, client: SMB2TestClient) {
        Task { try await server.stop() }
    }

    private func establishSession(_ client: SMB2TestClient) async throws {
        _ = try client.negotiate()
        _ = try client.sessionSetup()
        let treeResp = try client.treeConnect(shareName: "share")
        XCTAssertTrue(treeResp.isSuccess, "TREE_CONNECT should succeed")
    }
}
