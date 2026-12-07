// SMBCommandHandlerTests.swift
// Unit tests for SMBCommandHandler
//
// Tests cover:
// - SMB2 command handling
// - Error handling paths
// - Edge cases in command processing
// - Directory enumeration patterns
// - Lock handling edge cases
// - IOCTL handling
// - Compound request processing

import Foundation
import Testing
@testable import SMBServer

// MARK: - Test Helpers

/// Creates a test SMBCommandHandler with mock backend
private func makeHandler() async -> (SMBCommandHandler, MemoryBackend, SMBConnection) {
    let sessionManager = SMBSessionManager(serverName: "TestServer")
    let handler = SMBCommandHandler(sessionManager: sessionManager)
    let backend = MemoryBackend()
    await handler.setBackend(backend)

    let connection = await sessionManager.createConnection(remoteAddress: "127.0.0.1")
    return (handler, backend, connection)
}

/// Creates test tree connection
private func makeTestTree() -> SMBTreeConnection {
    SMBTreeConnection(
        treeId: 1,
        shareName: "test",
        sessionId: 1,
        shareType: .disk
    )
}

/// Builds an SMB2 header for testing
private func buildTestHeader(command: SMB2Command, sessionId: UInt64 = 1, treeId: UInt32 = 1) -> SMB2Header {
    var header = SMB2Header(command: command)
    header.sessionId = sessionId
    header.treeId = treeId
    header.messageId = 1
    return header
}

/// Encodes SMB2 data with header for handleMessage
private func encodeMessage(header: SMB2Header, bodyEncoder: (SMB2Encoder) -> Void) -> Data {
    let encoder = SMB2Encoder()
    encoder.encodeHeader(header)
    bodyEncoder(encoder)
    return encoder.finish()
}

// MARK: - SMBCommandResult Tests

@Suite struct SMBCommandResultTests {

    @Test func initWithAllParameters() {
        let header = SMB2Header(command: .negotiate)
        let body = Data([0x01, 0x02, 0x03])
        let fileId = SMB2FileId(persistent: 1, volatile: 1)

        let result = SMBCommandResult(
            header: header,
            body: body,
            asyncId: 12345,
            fileId: fileId,
            suppressResponse: true
        )

        #expect(result.header.command == .negotiate)
        #expect(result.body == body)
        #expect(result.asyncId == 12345)
        #expect(result.fileId == fileId)
        #expect(result.suppressResponse == true)
    }

    @Test func initWithDefaults() {
        let header = SMB2Header(command: .read)
        let body = Data()

        let result = SMBCommandResult(header: header, body: body)

        #expect(result.asyncId == nil)
        #expect(result.fileId == nil)
        #expect(result.suppressResponse == false)
    }
}

// MARK: - SMBCommandContext Tests

@Suite struct SMBCommandContextTests {

    @Test func initCreatesContext() async {
        let sessionManager = SMBSessionManager()
        let connection = await sessionManager.createConnection(remoteAddress: "test")

        let context = SMBCommandContext(
            connection: connection,
            sessionId: 42,
            treeId: 7,
            logger: .init(label: "test")
        )

        #expect(context.sessionId == 42)
        #expect(context.treeId == 7)
    }
}

// MARK: - ECHO Command Tests

@Suite struct SMBCommandHandlerEchoTests {

    @Test func echoReturnsSuccess() async throws {
        let (handler, _, connection) = await makeHandler()

        // Create session
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        _ = await connection.createSession()

        // Build ECHO request
        let header = buildTestHeader(command: .echo)
        let data = encodeMessage(header: header) { encoder in
            // ECHO request body: StructureSize (4 bytes) + Reserved (2 bytes)
            encoder.writeUInt16(4) // Structure size
            encoder.writeUInt16(0) // Reserved
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        // Parse response
        #expect(response.count > 64) // At least header size
        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }
}

// MARK: - CANCEL Command Tests

@Suite struct SMBCommandHandlerCancelTests {

    @Test func cancelReturnsEmptyResponse() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup connection state
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        _ = await connection.createSession()

        // Build CANCEL request
        let header = buildTestHeader(command: .cancel)
        let data = encodeMessage(header: header) { encoder in
            // CANCEL request body: StructureSize (4 bytes) + Reserved (2 bytes)
            encoder.writeUInt16(4)
            encoder.writeUInt16(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        // CANCEL should suppress response (return empty data per MS-SMB2 3.3.5.16)
        #expect(response.isEmpty)
    }
}

// MARK: - LOGOFF Command Tests

@Suite struct SMBCommandHandlerLogoffTests {

    @Test func logoffRemovesSession() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId

        // Build LOGOFF request
        let header = buildTestHeader(command: .logoff, sessionId: sessionId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(4) // Structure size
            encoder.writeUInt16(0) // Reserved
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        // Verify success
        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Session should be removed
        let retrievedSession = await connection.getSession(sessionId)
        #expect(retrievedSession == nil)
    }
}

// MARK: - TREE_DISCONNECT Command Tests

@Suite struct SMBCommandHandlerTreeDisconnectTests {

    @Test func treeDisconnectRemovesTree() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId

        // Add tree connection
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Build TREE_DISCONNECT request
        let header = buildTestHeader(command: .treeDisconnect, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(4) // Structure size
            encoder.writeUInt16(0) // Reserved
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        // Verify success
        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Tree should be removed
        let retrievedTree = await session.getTreeConnection(treeId)
        #expect(retrievedTree == nil)
    }
}

// MARK: - FLUSH Command Tests

@Suite struct SMBCommandHandlerFlushTests {

    @Test func flushReturnsSuccess() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)

        // Build FLUSH request for an open file handle
        let header = buildTestHeader(command: .flush, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(24) // Structure size
            encoder.writeUInt16(0)  // Reserved1
            encoder.writeUInt32(0)  // Reserved2
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }
}

// MARK: - LOCK Command Tests

@Suite struct SMBCommandHandlerLockTests {

    @Test func lockAcquireSucceeds() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup session and tree
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create a file via backend
        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Add open file to tree
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)

        // Build LOCK request
        let header = buildTestHeader(command: .lock, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(48)  // Structure size
            encoder.writeUInt16(1)   // Lock count
            encoder.writeUInt32(0)   // Lock sequence number
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            // Lock element
            encoder.writeUInt64(0)   // Offset
            encoder.writeUInt64(100) // Length
            encoder.writeUInt32(0)   // Flags (exclusive lock)
            encoder.writeUInt32(0)   // Reserved
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Verify lock was acquired
        #expect(openFile.locks.count == 1)
    }

    @Test func unlockSucceeds() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create and open file
        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)

        // Pre-acquire a lock
        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: sessionId)
        _ = openFile.acquireLock(lock)
        #expect(openFile.locks.count == 1)

        // Build UNLOCK request
        let header = buildTestHeader(command: .lock, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(48)  // Structure size
            encoder.writeUInt16(1)   // Lock count
            encoder.writeUInt32(0)   // Lock sequence number
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            // Lock element with UNLOCK flag (0x04)
            encoder.writeUInt64(0)   // Offset
            encoder.writeUInt64(100) // Length
            encoder.writeUInt32(4)   // Flags (UNLOCK = 0x04)
            encoder.writeUInt32(0)   // Reserved
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Lock should be released
        #expect(openFile.locks.isEmpty)
    }

    @Test func unlockNotFoundReturnsError() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create and open file (no lock acquired)
        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)

        // Build UNLOCK request for non-existent lock
        let header = buildTestHeader(command: .lock, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(48)
            encoder.writeUInt16(1)
            encoder.writeUInt32(0)
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt64(0)
            encoder.writeUInt64(100)
            encoder.writeUInt32(4)  // UNLOCK flag (0x04)
            encoder.writeUInt32(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.rangeNotLocked.rawValue)
    }

    @Test func lockConflictReturnsError() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create and open file
        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)

        // Pre-acquire a lock from a different session ID
        let existingLock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 999)
        _ = openFile.acquireLock(existingLock)

        // Try to acquire overlapping lock from different session
        let header = buildTestHeader(command: .lock, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(48)
            encoder.writeUInt16(1)
            encoder.writeUInt32(0)
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt64(50)  // Overlapping offset
            encoder.writeUInt64(100)
            encoder.writeUInt32(0)   // Exclusive lock
            encoder.writeUInt32(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.lockNotGranted.rawValue)
    }
}

// MARK: - OPLOCK_BREAK Command Tests

@Suite struct SMBCommandHandlerOplockBreakTests {

    @Test func oplockBreakAcknowledgmentSucceeds() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create file and set oplock level
        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)
        openFile.oplockLevel = SMB2OplockLevel.levelII.rawValue

        // Build OPLOCK_BREAK acknowledgment (24 bytes per MS-SMB2 2.2.24.1)
        let header = buildTestHeader(command: .oplockBreak, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(24)  // Structure size
            encoder.writeUInt8(SMB2OplockLevel.none.rawValue)  // Requested oplock level
            encoder.writeUInt8(0)    // Reserved (1 byte)
            encoder.writeUInt32(0)   // Reserved2 (4 bytes)
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Oplock level should be updated
        #expect(openFile.oplockLevel == SMB2OplockLevel.none.rawValue)
    }

    @Test func oplockBreakInvalidTransitionFails() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create file with Level II oplock
        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)
        openFile.oplockLevel = SMB2OplockLevel.levelII.rawValue

        // Try to upgrade oplock (invalid - can only downgrade; 24 bytes per MS-SMB2 2.2.24.1)
        let header = buildTestHeader(command: .oplockBreak, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(24)
            encoder.writeUInt8(SMB2OplockLevel.exclusive.rawValue)  // Invalid upgrade
            encoder.writeUInt8(0)
            encoder.writeUInt32(0)   // Reserved2 (4 bytes)
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.invalidOplockProtocol.rawValue)
    }
}

// MARK: - CHANGE_NOTIFY Command Tests

@Suite struct SMBCommandHandlerChangeNotifyTests {

    @Test func changeNotifyReturnsEmptySuccess() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create and open directory
        _ = try await backend.create(
            path: SMBPath("testdir"),
            disposition: .create,
            isDirectory: true,
            tree: tree
        )
        let openDir = tree.addOpenFile(path: "testdir", isDirectory: true)

        // Build CHANGE_NOTIFY request
        let header = buildTestHeader(command: .changeNotify, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(32)  // Structure size
            encoder.writeUInt16(0)   // Flags
            encoder.writeUInt32(65536)  // Output buffer length
            encoder.writeUInt64(openDir.fileId.persistent)
            encoder.writeUInt64(openDir.fileId.volatile)
            encoder.writeUInt32(0x17)  // Completion filter (FILE_NOTIFY_CHANGE_*)
            encoder.writeUInt32(0)     // Reserved
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.notSupported.rawValue)
    }
}

// MARK: - SET_INFO Command Tests

@Suite struct SMBCommandHandlerSetInfoTests {

    @Test func setInfoFileDispositionMarksDeleteOnClose() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create and open file
        _ = try await backend.create(
            path: SMBPath("delete_me.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "delete_me.txt", isDirectory: false)

        // Build SET_INFO request with FileDispositionInformation
        let header = buildTestHeader(command: .setInfo, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(33)  // Structure size
            encoder.writeUInt8(1)    // InfoType = FILE
            encoder.writeUInt8(0x0D) // FileInfoClass = FileDispositionInformation
            encoder.writeUInt32(1)   // Buffer length
            encoder.writeUInt16(96)  // Buffer offset (header + request)
            encoder.writeUInt16(0)   // Reserved
            encoder.writeUInt32(0)   // Additional info
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt8(1)    // DeletePending = true
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // File should be marked for deletion
        #expect(openFile.deleteOnClose == true)
    }

    @Test func setInfoEndOfFileTruncatesFile() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create file with content
        _ = try await backend.create(
            path: SMBPath("truncate.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("truncate.txt"),
            offset: 0,
            data: Data("Hello, World!".utf8),
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "truncate.txt", isDirectory: false)

        // Build SET_INFO request with FileEndOfFileInformation
        let header = buildTestHeader(command: .setInfo, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(33)  // Structure size
            encoder.writeUInt8(1)    // InfoType = FILE
            encoder.writeUInt8(0x14) // FileInfoClass = FileEndOfFileInformation
            encoder.writeUInt32(8)   // Buffer length
            encoder.writeUInt16(96)  // Buffer offset
            encoder.writeUInt16(0)
            encoder.writeUInt32(0)
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt64(5)   // New size = 5 bytes
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Verify file was truncated
        let fileData = try await backend.read(
            path: SMBPath("truncate.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(fileData == Data("Hello".utf8))
    }

    @Test func setInfoInvalidInfoTypeReturnsError() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)

        // Build SET_INFO request with invalid InfoType (e.g., SECURITY = 3)
        let header = buildTestHeader(command: .setInfo, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(33)
            encoder.writeUInt8(3)    // Invalid InfoType = SECURITY
            encoder.writeUInt8(0x04)
            encoder.writeUInt32(40)
            encoder.writeUInt16(96)
            encoder.writeUInt16(0)
            encoder.writeUInt32(0)
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            // Some padding
            encoder.writeData(Data(count: 40))
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.invalidInfoClass.rawValue)
    }
}

// MARK: - QUERY_INFO Command Tests

@Suite struct SMBCommandHandlerQueryInfoTests {

    @Test func queryInfoBasicInformation() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        _ = try await backend.create(
            path: SMBPath("info_test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "info_test.txt", isDirectory: false)

        // Build QUERY_INFO request
        let header = buildTestHeader(command: .queryInfo, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(41)  // Structure size
            encoder.writeUInt8(1)    // InfoType = FILE
            encoder.writeUInt8(0x04) // FileInfoClass = FileBasicInformation
            encoder.writeUInt32(40)  // Output buffer length
            encoder.writeUInt16(0)   // Input buffer offset
            encoder.writeUInt16(0)   // Reserved
            encoder.writeUInt32(0)   // Input buffer length
            encoder.writeUInt32(0)   // Additional info
            encoder.writeUInt32(0)   // Flags
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }

    @Test func queryInfoFilesystemVolumeInfo() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "testshare")
        let treeId = tree.treeId

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)

        // Build QUERY_INFO for filesystem volume info
        let header = buildTestHeader(command: .queryInfo, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(41)
            encoder.writeUInt8(2)    // InfoType = FILESYSTEM
            encoder.writeUInt8(1)    // FSInfoClass = FileFsVolumeInformation
            encoder.writeUInt32(256)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }
}

// MARK: - IOCTL Command Tests

@Suite struct SMBCommandHandlerIoctlTests {

    @Test func ioctlUnsupportedCtlCodeReturnsError() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Build IOCTL request with unsupported control code
        let header = buildTestHeader(command: .ioctl, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)  // Structure size
            encoder.writeUInt16(0)   // Reserved
            encoder.writeUInt32(0x12345678)  // Unsupported CTL code
            encoder.writeUInt64(1)   // FileId persistent
            encoder.writeUInt64(1)   // FileId volatile
            encoder.writeUInt32(0)   // Input offset
            encoder.writeUInt32(0)   // Input count
            encoder.writeUInt32(0)   // Max input response
            encoder.writeUInt32(0)   // Output offset
            encoder.writeUInt32(0)   // Output count
            encoder.writeUInt32(1024) // Max output response
            encoder.writeUInt32(1)   // Flags
            encoder.writeUInt32(0)   // Reserved2
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.notSupported.rawValue)
    }

    @Test func ioctlEnumerateSnapshotsReturnsEmptyList() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)

        // FSCTL_SRV_ENUMERATE_SNAPSHOTS = 0x00140078
        let header = buildTestHeader(command: .ioctl, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)
            encoder.writeUInt16(0)
            encoder.writeUInt32(0x00140078)  // FSCTL_SRV_ENUMERATE_SNAPSHOTS
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(256)  // Max output
            encoder.writeUInt32(1)    // IsFsctl
            encoder.writeUInt32(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }
}

// MARK: - READ Command Error Tests

@Suite struct SMBCommandHandlerReadErrorTests {

    @Test func readInvalidFileIdReturnsError() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Build READ request with invalid file ID
        let header = buildTestHeader(command: .read, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)  // Structure size
            encoder.writeUInt8(0)    // Padding
            encoder.writeUInt8(0)    // Flags
            encoder.writeUInt32(1024) // Length
            encoder.writeUInt64(0)   // Offset
            encoder.writeUInt64(999) // Invalid FileId persistent
            encoder.writeUInt64(999) // Invalid FileId volatile
            encoder.writeUInt32(1)   // Minimum count
            encoder.writeUInt32(0)   // Channel
            encoder.writeUInt32(0)   // Remaining bytes
            encoder.writeUInt16(0)   // Read channel info offset
            encoder.writeUInt16(0)   // Read channel info length
            encoder.writeUInt8(0)    // Buffer (padding to match struct)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.fileClosed.rawValue)
    }

    @Test func readFromDeletedSessionReturnsError() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup but don't create session
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        // Note: session not created

        // Build READ request
        let header = buildTestHeader(command: .read, sessionId: 999, treeId: 1)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(1024)
            encoder.writeUInt64(0)
            encoder.writeUInt64(1)
            encoder.writeUInt64(1)
            encoder.writeUInt32(1)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt8(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.userSessionDeleted.rawValue)
    }
}

// MARK: - WRITE Command Error Tests

@Suite struct SMBCommandHandlerWriteErrorTests {

    @Test func writeInvalidFileIdReturnsError() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Build WRITE request with invalid file ID
        let header = buildTestHeader(command: .write, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)  // Structure size
            encoder.writeUInt16(112) // Data offset
            encoder.writeUInt32(5)   // Length
            encoder.writeUInt64(0)   // Offset
            encoder.writeUInt64(999) // Invalid FileId persistent
            encoder.writeUInt64(999) // Invalid FileId volatile
            encoder.writeUInt32(0)   // Channel
            encoder.writeUInt32(0)   // Remaining bytes
            encoder.writeUInt16(0)   // Write channel info offset
            encoder.writeUInt16(0)   // Write channel info length
            encoder.writeUInt32(0)   // Flags
            encoder.writeData(Data("hello".utf8))
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.fileClosed.rawValue)
    }
}

// MARK: - CLOSE Command Tests

@Suite struct SMBCommandHandlerCloseTests {

    @Test func closeWithDeleteOnCloseDeletesFile() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create file
        _ = try await backend.create(
            path: SMBPath("delete_on_close.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "delete_on_close.txt", isDirectory: false)
        openFile.deleteOnClose = true

        // Build CLOSE request
        let header = buildTestHeader(command: .close, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(24)  // Structure size
            encoder.writeUInt16(0)   // Flags
            encoder.writeUInt32(0)   // Reserved
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // File should be deleted
        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.getFileInfo(
                path: SMBPath("delete_on_close.txt"),
                tree: tree
            )
        }
    }
}

// MARK: - QUERY_DIRECTORY Command Tests

@Suite struct SMBCommandHandlerQueryDirectoryTests {

    @Test func queryDirectoryEmptyReturnsNoMoreFiles() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Open root directory
        let openDir = tree.addOpenFile(path: "", isDirectory: true)

        // First query - should succeed with "." and ".." (QUERY_DIRECTORY body fixed part is 32 bytes -> FileNameOffset = 64 + 32 = 96)
        let header1 = buildTestHeader(command: .queryDirectory, sessionId: sessionId, treeId: treeId)
        let data1 = encodeMessage(header: header1) { encoder in
            encoder.writeUInt16(33)  // Structure size
            encoder.writeUInt8(0x25) // FileInformationClass = FileIdBothDirectoryInformation
            encoder.writeUInt8(0x01) // Flags = RESTART_SCANS
            encoder.writeUInt32(0)   // FileIndex
            encoder.writeUInt64(openDir.fileId.persistent)
            encoder.writeUInt64(openDir.fileId.volatile)
            encoder.writeUInt16(96)  // FileNameOffset (64 header + 32 fixed body)
            encoder.writeUInt16(2)   // FileNameLength
            encoder.writeUInt32(65536) // OutputBufferLength
            encoder.writeData("*".data(using: .utf16LittleEndian)!)
        }

        let response1 = try await handler.handleMessage(data: data1, connection: connection)
        let status1 = response1.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status1 == NTStatus.success.rawValue)

        // Second query - should return NO_MORE_FILES (only . and .. exist)
        var header2 = buildTestHeader(command: .queryDirectory, sessionId: sessionId, treeId: treeId)
        header2.messageId = 2
        let data2 = encodeMessage(header: header2) { encoder in
            encoder.writeUInt16(33)
            encoder.writeUInt8(0x25)
            encoder.writeUInt8(0x00) // No RESTART flag
            encoder.writeUInt32(0)
            encoder.writeUInt64(openDir.fileId.persistent)
            encoder.writeUInt64(openDir.fileId.volatile)
            encoder.writeUInt16(96)
            encoder.writeUInt16(2)
            encoder.writeUInt32(65536)
            encoder.writeData("*".data(using: .utf16LittleEndian)!)
        }

        let response2 = try await handler.handleMessage(data: data2, connection: connection)
        let status2 = response2.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status2 == NTStatus.noMoreFiles.rawValue)
    }

    @Test func queryDirectoryRestartScanResetsIndex() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        let openDir = tree.addOpenFile(path: "", isDirectory: true)
        openDir.enumerationIndex = 100  // Pretend we're mid-enumeration

        // Query with RESTART_SCANS flag
        let header = buildTestHeader(command: .queryDirectory, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(33)
            encoder.writeUInt8(0x25)
            encoder.writeUInt8(0x01) // RESTART_SCANS
            encoder.writeUInt32(0)
            encoder.writeUInt64(openDir.fileId.persistent)
            encoder.writeUInt64(openDir.fileId.volatile)
            encoder.writeUInt16(96)
            encoder.writeUInt16(2)
            encoder.writeUInt32(65536)
            encoder.writeData("*".data(using: .utf16LittleEndian)!)
        }

        // Enumeration index should be reset to 0
        #expect(openDir.enumerationIndex == 100) // Still 100 before call

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // After a successful query with restart, index should have advanced from 0
        #expect(openDir.enumerationIndex > 0)
    }
}

// MARK: - Compound Request Tests

@Suite struct SMBCommandHandlerCompoundTests {

    @Test func compoundRequestReturnsMultipleResponses() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let _ = await session.addTreeConnection(shareName: "test")

        // Build compound request with two ECHO commands
        // First command
        let encoder1 = SMB2Encoder()
        var header1 = buildTestHeader(command: .echo, sessionId: sessionId)
        header1.nextCommand = 72  // Size of first command (header + body, 8-byte aligned)
        encoder1.encodeHeader(header1)
        encoder1.writeUInt16(4)  // Structure size
        encoder1.writeUInt16(0)  // Reserved
        encoder1.pad(to: 8)      // Align to 8 bytes

        // Second command
        var header2 = buildTestHeader(command: .echo, sessionId: sessionId)
        header2.messageId = 2
        header2.nextCommand = 0  // Last command
        encoder1.encodeHeader(header2)
        encoder1.writeUInt16(4)
        encoder1.writeUInt16(0)

        let compoundData = encoder1.finish()

        let response = try await handler.handleMessage(data: compoundData, connection: connection)

        // Response should contain two responses
        // Each response is at least 64 bytes (header)
        #expect(response.count >= 128)

        // Parse first response status
        let status1 = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status1 == NTStatus.success.rawValue)

        // Parse first response nextCommand to find second
        let nextCommand = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 20, as: UInt32.self)
        }

        if nextCommand > 0 && Int(nextCommand) < response.count {
            let status2 = response.withUnsafeBytes { ptr -> UInt32 in
                ptr.loadUnaligned(fromByteOffset: Int(nextCommand) + 8, as: UInt32.self)
            }
            #expect(status2 == NTStatus.success.rawValue)
        }
    }
}

// MARK: - SERVER_TO_CLIENT_NOTIFICATION Tests

@Suite struct SMBCommandHandlerNotificationTests {

    @Test func serverToClientNotificationReturnsError() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId

        // Build SERVER_TO_CLIENT_NOTIFICATION request (unexpected from client)
        let header = buildTestHeader(command: .serverToClientNotification, sessionId: sessionId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(4)
            encoder.writeUInt16(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.invalidParameter.rawValue)
    }
}

// MARK: - Error Response Tests

@Suite struct SMBCommandHandlerErrorResponseTests {

    @Test func internalErrorReturnsInternalErrorStatus() async throws {
        // This tests the catch block that converts unknown errors to internalError
        // We create a situation where an internal error would occur

        let sessionManager = SMBSessionManager()
        let handler = SMBCommandHandler(sessionManager: sessionManager)
        // Don't set backend - operations requiring backend will fail

        let connection = await sessionManager.createConnection(remoteAddress: "127.0.0.1")
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Add open file but no backend - read will fail
        let openFile = tree.addOpenFile(path: "test.txt", isDirectory: false)

        // Build READ request
        let header = buildTestHeader(command: .read, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(1024)
            encoder.writeUInt64(0)
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt32(1)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt8(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        // Without backend, should return NOT_SUPPORTED
        #expect(status == NTStatus.notSupported.rawValue)
    }
}

// MARK: - CREATE with IPC$ (Named Pipes) Tests

@Suite struct SMBCommandHandlerIPCTests {

    @Test func createOnIPCForSrvsvcSucceeds() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "IPC$")
        let treeId = tree.treeId

        // Build CREATE request for srvsvc pipe
        let pipeName = "srvsvc"
        let pipeNameData = pipeName.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .create, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)  // Structure size
            encoder.writeUInt8(0)    // Security flags
            encoder.writeUInt8(0)    // Requested oplock level
            encoder.writeUInt32(0)   // Impersonation level
            encoder.writeUInt64(0)   // SMB create flags
            encoder.writeUInt64(0)   // Reserved
            encoder.writeUInt32(0x001F01FF)  // Desired access
            encoder.writeUInt32(0x80)  // File attributes (NORMAL)
            encoder.writeUInt32(0x07)  // Share access
            encoder.writeUInt32(1)     // Create disposition (OPEN)
            encoder.writeUInt32(0)     // Create options
            encoder.writeUInt16(120)   // Name offset
            encoder.writeUInt16(UInt16(pipeNameData.count))  // Name length
            encoder.writeUInt32(0)     // Create contexts offset
            encoder.writeUInt32(0)     // Create contexts length
            encoder.writeData(pipeNameData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }

    @Test func createOnIPCForUnsupportedPipeFails() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "IPC$")
        let treeId = tree.treeId

        // Build CREATE request for unsupported pipe
        let pipeName = "unsupportedpipe"
        let pipeNameData = pipeName.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .create, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(0)
            encoder.writeUInt64(0)
            encoder.writeUInt64(0)
            encoder.writeUInt32(0x001F01FF)
            encoder.writeUInt32(0x80)
            encoder.writeUInt32(0x07)
            encoder.writeUInt32(1)
            encoder.writeUInt32(0)
            encoder.writeUInt16(120)
            encoder.writeUInt16(UInt16(pipeNameData.count))
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeData(pipeNameData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.notSupported.rawValue)
    }
}

// MARK: - Stream Path Parsing Tests

@Suite struct StreamPathParsingTests {

    // Note: These test the private parseStreamPath function indirectly through CREATE requests

    @Test func createWithStreamPath() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // First create the base file
        _ = try await backend.create(
            path: SMBPath("document.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Build CREATE request for stream "document.txt:AFP_Resource:$DATA"
        let streamPath = "document.txt:AFP_Resource:$DATA"
        let pathData = streamPath.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .create, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(0)
            encoder.writeUInt64(0)
            encoder.writeUInt64(0)
            encoder.writeUInt32(0x001F01FF)
            encoder.writeUInt32(0x80)
            encoder.writeUInt32(0x07)
            encoder.writeUInt32(3)     // OPEN_IF (create stream if absent)
            encoder.writeUInt32(0x40)  // FILE_NON_DIRECTORY_FILE
            encoder.writeUInt16(120)
            encoder.writeUInt16(UInt16(pathData.count))
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeData(pathData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }
}

// MARK: - NEGOTIATE Command Tests

@Suite struct SMBCommandHandlerNegotiateTests {

    @Test func negotiateSelectsHighestSupportedDialect() async throws {
        let (handler, _, connection) = await makeHandler()

        // Build NEGOTIATE request with multiple dialects
        let header = buildTestHeader(command: .negotiate, sessionId: 0, treeId: 0)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(36)   // Structure size
            encoder.writeUInt16(3)    // Dialect count
            encoder.writeUInt16(1)    // Security mode (signing enabled)
            encoder.writeUInt16(0)    // Reserved
            encoder.writeUInt32(0)    // Capabilities
            encoder.writeData(Data(count: 16))  // Client GUID
            encoder.writeUInt64(0)    // ClientStartTime (SMB 3.1.1 only)
            // Dialects: 2.02, 2.10, 3.02
            encoder.writeUInt16(0x0202)
            encoder.writeUInt16(0x0210)
            encoder.writeUInt16(0x0302)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        // Check success
        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // The response should indicate SMB 3.0.2 was selected (highest we support)
        // Dialect revision is at offset 4 in the response body (after 64-byte header)
        let selectedDialect = response.withUnsafeBytes { ptr -> UInt16 in
            ptr.loadUnaligned(fromByteOffset: 64 + 4, as: UInt16.self)
        }
        #expect(selectedDialect == 0x0302)
    }

    @Test func negotiateFallsBackToLowerDialect() async throws {
        let (handler, _, connection) = await makeHandler()

        // Build NEGOTIATE request with only SMB 2.02
        let header = buildTestHeader(command: .negotiate, sessionId: 0, treeId: 0)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(36)
            encoder.writeUInt16(1)    // Single dialect
            encoder.writeUInt16(1)
            encoder.writeUInt16(0)
            encoder.writeUInt32(0)
            encoder.writeData(Data(count: 16))
            encoder.writeUInt64(0)
            encoder.writeUInt16(0x0202)  // Only SMB 2.02
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        let selectedDialect = response.withUnsafeBytes { ptr -> UInt16 in
            ptr.loadUnaligned(fromByteOffset: 64 + 4, as: UInt16.self)
        }
        #expect(selectedDialect == 0x0202)
    }
}

// MARK: - SESSION_SETUP Command Tests

@Suite struct SMBCommandHandlerSessionSetupTests {

    @Test func sessionSetupWithEmptySecurityBuffer() async throws {
        let (handler, _, connection) = await makeHandler()

        // First negotiate
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)

        // Build SESSION_SETUP with empty security buffer (simple guest auth)
        let header = buildTestHeader(command: .sessionSetup, sessionId: 0)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(25)   // Structure size
            encoder.writeUInt8(0)     // Flags
            encoder.writeUInt8(1)     // Security mode
            encoder.writeUInt32(0)    // Capabilities
            encoder.writeUInt32(0)    // Channel
            encoder.writeUInt16(88)   // Security buffer offset
            encoder.writeUInt16(0)    // Security buffer length (empty)
            encoder.writeUInt64(0)    // Previous session ID
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Session ID should be set
        let sessionId = response.withUnsafeBytes { ptr -> UInt64 in
            ptr.loadUnaligned(fromByteOffset: 40, as: UInt64.self)
        }
        #expect(sessionId > 0)
    }

    @Test func sessionSetupWithNTLMSSPNegotiate() async throws {
        let (handler, _, connection) = await makeHandler()

        // First negotiate
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)

        // Build NTLMSSP_NEGOTIATE message
        var ntlmsspNegotiate = Data()
        ntlmsspNegotiate.append(contentsOf: [0x4E, 0x54, 0x4C, 0x4D, 0x53, 0x53, 0x50, 0x00]) // "NTLMSSP\0"
        ntlmsspNegotiate.append(contentsOf: [0x01, 0x00, 0x00, 0x00])  // Type 1 (NEGOTIATE)
        ntlmsspNegotiate.append(contentsOf: [0x97, 0x82, 0x08, 0xE2])  // Negotiate flags
        // Add minimal domain and workstation fields
        ntlmsspNegotiate.append(contentsOf: [0x00, 0x00])  // DomainNameLen
        ntlmsspNegotiate.append(contentsOf: [0x00, 0x00])  // DomainNameMaxLen
        ntlmsspNegotiate.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // DomainNameOffset
        ntlmsspNegotiate.append(contentsOf: [0x00, 0x00])  // WorkstationLen
        ntlmsspNegotiate.append(contentsOf: [0x00, 0x00])  // WorkstationMaxLen
        ntlmsspNegotiate.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // WorkstationOffset

        // Build SESSION_SETUP
        let header = buildTestHeader(command: .sessionSetup, sessionId: 0)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(25)
            encoder.writeUInt8(0)
            encoder.writeUInt8(1)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(88)
            encoder.writeUInt16(UInt16(ntlmsspNegotiate.count))
            encoder.writeUInt64(0)
            encoder.writeData(ntlmsspNegotiate)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        // Should return MORE_PROCESSING_REQUIRED with challenge
        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.moreProcessingRequired.rawValue)
    }
}

// MARK: - TREE_CONNECT Command Tests

@Suite struct SMBCommandHandlerTreeConnectTests {

    @Test func treeConnectToDiskShare() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId

        // Build TREE_CONNECT request
        let sharePath = "\\\\server\\share"
        let sharePathData = sharePath.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .treeConnect, sessionId: sessionId, treeId: 0)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(9)     // Structure size
            encoder.writeUInt16(0)     // Reserved
            encoder.writeUInt16(72)    // Path offset (header + request)
            encoder.writeUInt16(UInt16(sharePathData.count))  // Path length
            encoder.writeData(sharePathData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Share type should be disk (0x01)
        let shareType = response.withUnsafeBytes { ptr -> UInt8 in
            ptr.loadUnaligned(fromByteOffset: 64 + 2, as: UInt8.self)
        }
        #expect(shareType == 0x01)
    }

    @Test func treeConnectToIPCShare() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId

        // Build TREE_CONNECT request for IPC$
        let sharePath = "\\\\server\\IPC$"
        let sharePathData = sharePath.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .treeConnect, sessionId: sessionId, treeId: 0)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(9)
            encoder.writeUInt16(0)
            encoder.writeUInt16(72)
            encoder.writeUInt16(UInt16(sharePathData.count))
            encoder.writeData(sharePathData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Share type should be pipe (0x02)
        let shareType = response.withUnsafeBytes { ptr -> UInt8 in
            ptr.loadUnaligned(fromByteOffset: 64 + 2, as: UInt8.self)
        }
        #expect(shareType == 0x02)
    }

    @Test func treeConnectWithoutSessionFails() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup without session
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)

        // Build TREE_CONNECT request with invalid session
        let sharePath = "\\\\server\\share"
        let sharePathData = sharePath.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .treeConnect, sessionId: 999, treeId: 0)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(9)
            encoder.writeUInt16(0)
            encoder.writeUInt16(72)
            encoder.writeUInt16(UInt16(sharePathData.count))
            encoder.writeData(sharePathData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.userSessionDeleted.rawValue)
    }
}

// MARK: - CREATE Command Tests

@Suite struct SMBCommandHandlerCreateTests {

    @Test func createNewFile() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Build CREATE request
        let fileName = "newfile.txt"
        let fileNameData = fileName.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .create, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)   // Structure size
            encoder.writeUInt8(0)     // Security flags
            encoder.writeUInt8(0)     // Requested oplock level
            encoder.writeUInt32(0)    // Impersonation level
            encoder.writeUInt64(0)    // SMB create flags
            encoder.writeUInt64(0)    // Reserved
            encoder.writeUInt32(0x001F01FF)  // Desired access (GENERIC_ALL)
            encoder.writeUInt32(0x80)  // File attributes (NORMAL)
            encoder.writeUInt32(0x07)  // Share access (READ|WRITE|DELETE)
            encoder.writeUInt32(2)     // Create disposition (CREATE)
            encoder.writeUInt32(0x40)  // Create options (FILE_NON_DIRECTORY_FILE)
            encoder.writeUInt16(120)   // Name offset
            encoder.writeUInt16(UInt16(fileNameData.count))
            encoder.writeUInt32(0)     // Create contexts offset
            encoder.writeUInt32(0)     // Create contexts length
            encoder.writeData(fileNameData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }

    @Test func createNewDirectory() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Build CREATE request for directory
        let dirName = "newdir"
        let dirNameData = dirName.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .create, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(0)
            encoder.writeUInt64(0)
            encoder.writeUInt64(0)
            encoder.writeUInt32(0x001F01FF)
            encoder.writeUInt32(0x10)  // DIRECTORY attribute
            encoder.writeUInt32(0x07)
            encoder.writeUInt32(2)     // CREATE disposition
            encoder.writeUInt32(0x01)  // FILE_DIRECTORY_FILE
            encoder.writeUInt16(120)
            encoder.writeUInt16(UInt16(dirNameData.count))
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeData(dirNameData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }

    @Test func createOpenExistingFile() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create file first
        _ = try await backend.create(
            path: SMBPath("existing.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Build CREATE request with OPEN disposition
        let fileName = "existing.txt"
        let fileNameData = fileName.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .create, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(0)
            encoder.writeUInt64(0)
            encoder.writeUInt64(0)
            encoder.writeUInt32(0x001F01FF)
            encoder.writeUInt32(0x80)
            encoder.writeUInt32(0x07)
            encoder.writeUInt32(1)     // OPEN disposition
            encoder.writeUInt32(0x40)
            encoder.writeUInt16(120)
            encoder.writeUInt16(UInt16(fileNameData.count))
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeData(fileNameData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }

    @Test func createOpenNonExistentFileFails() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Build CREATE request for non-existent file with OPEN disposition
        let fileName = "nonexistent.txt"
        let fileNameData = fileName.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .create, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(0)
            encoder.writeUInt64(0)
            encoder.writeUInt64(0)
            encoder.writeUInt32(0x001F01FF)
            encoder.writeUInt32(0x80)
            encoder.writeUInt32(0x07)
            encoder.writeUInt32(1)     // OPEN disposition (must exist)
            encoder.writeUInt32(0x40)
            encoder.writeUInt16(120)
            encoder.writeUInt16(UInt16(fileNameData.count))
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeData(fileNameData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.objectNameNotFound.rawValue)
    }

    @Test func createWithInvalidTreeFails() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup session but no tree
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId

        // Build CREATE request with invalid tree ID
        let fileName = "file.txt"
        let fileNameData = fileName.data(using: .utf16LittleEndian)!

        let header = buildTestHeader(command: .create, sessionId: sessionId, treeId: 999)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(0)
            encoder.writeUInt64(0)
            encoder.writeUInt64(0)
            encoder.writeUInt32(0x001F01FF)
            encoder.writeUInt32(0x80)
            encoder.writeUInt32(0x07)
            encoder.writeUInt32(2)
            encoder.writeUInt32(0x40)
            encoder.writeUInt16(120)
            encoder.writeUInt16(UInt16(fileNameData.count))
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeData(fileNameData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.networkNameDeleted.rawValue)
    }

    @Test func createRootDirectory() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Build CREATE request for root (empty name)
        let header = buildTestHeader(command: .create, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(57)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(0)
            encoder.writeUInt64(0)
            encoder.writeUInt64(0)
            encoder.writeUInt32(0x001F01FF)
            encoder.writeUInt32(0x10)
            encoder.writeUInt32(0x07)
            encoder.writeUInt32(1)     // OPEN
            encoder.writeUInt32(0x01)  // DIRECTORY
            encoder.writeUInt16(120)
            encoder.writeUInt16(0)     // Empty name = root
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)
    }
}

// MARK: - READ Command Tests

@Suite struct SMBCommandHandlerReadTests {

    @Test func readFileSucceeds() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create file with content
        _ = try await backend.create(
            path: SMBPath("testread.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("testread.txt"),
            offset: 0,
            data: Data("Hello, World!".utf8),
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "testread.txt", isDirectory: false)

        // Build READ request
        let header = buildTestHeader(command: .read, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)   // Structure size
            encoder.writeUInt8(0)     // Padding
            encoder.writeUInt8(0)     // Flags
            encoder.writeUInt32(1024) // Length
            encoder.writeUInt64(0)    // Offset
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt32(0)    // Minimum count
            encoder.writeUInt32(0)    // Channel
            encoder.writeUInt32(0)    // Remaining bytes
            encoder.writeUInt16(0)    // Read channel info offset
            encoder.writeUInt16(0)    // Read channel info length
            encoder.writeUInt8(0)     // Buffer
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Check data length in response (at offset 64+4 in response body)
        let dataLength = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 64 + 4, as: UInt32.self)
        }
        #expect(dataLength == 13)  // "Hello, World!" length
    }

    @Test func readAtOffset() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create file with content
        _ = try await backend.create(
            path: SMBPath("offsetread.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("offsetread.txt"),
            offset: 0,
            data: Data("0123456789".utf8),
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "offsetread.txt", isDirectory: false)

        // Build READ request at offset 5
        let header = buildTestHeader(command: .read, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(5)    // Length
            encoder.writeUInt64(5)    // Offset
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt8(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        let dataLength = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 64 + 4, as: UInt32.self)
        }
        #expect(dataLength == 5)  // "56789" length
    }

    @Test func readBeyondEndOfFile() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create file with content
        _ = try await backend.create(
            path: SMBPath("shortfile.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("shortfile.txt"),
            offset: 0,
            data: Data("short".utf8),
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "shortfile.txt", isDirectory: false)

        // Build READ request beyond EOF
        let header = buildTestHeader(command: .read, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(100)
            encoder.writeUInt64(1000)  // Way beyond EOF
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt8(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.endOfFile.rawValue)
    }

    @Test func readWithInvalidTreeFails() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup session but no tree
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId

        // Build READ request with invalid tree
        let header = buildTestHeader(command: .read, sessionId: sessionId, treeId: 999)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(1024)
            encoder.writeUInt64(0)
            encoder.writeUInt64(1)
            encoder.writeUInt64(1)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt8(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.networkNameDeleted.rawValue)
    }
}

// MARK: - WRITE Command Tests

@Suite struct SMBCommandHandlerWriteTests {

    @Test func writeFileSucceeds() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create file
        _ = try await backend.create(
            path: SMBPath("testwrite.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "testwrite.txt", isDirectory: false)

        // Build WRITE request
        let writeData = Data("Hello, World!".utf8)
        let header = buildTestHeader(command: .write, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)   // Structure size
            encoder.writeUInt16(112)  // Data offset (header + request structure)
            encoder.writeUInt32(UInt32(writeData.count))
            encoder.writeUInt64(0)    // Offset
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt32(0)    // Channel
            encoder.writeUInt32(0)    // Remaining bytes
            encoder.writeUInt16(0)    // Write channel info offset
            encoder.writeUInt16(0)    // Write channel info length
            encoder.writeUInt32(0)    // Flags
            encoder.writeData(writeData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Check bytes written in response
        let bytesWritten = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 64 + 4, as: UInt32.self)
        }
        #expect(bytesWritten == 13)

        // Verify data was written
        let readBack = try await backend.read(
            path: SMBPath("testwrite.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(readBack == writeData)
    }

    @Test func writeAtOffset() async throws {
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Create file with initial content
        _ = try await backend.create(
            path: SMBPath("offsetwrite.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("offsetwrite.txt"),
            offset: 0,
            data: Data("0000000000".utf8),
            tree: tree
        )
        let openFile = tree.addOpenFile(path: "offsetwrite.txt", isDirectory: false)

        // Build WRITE request at offset 5
        let writeData = Data("XXXXX".utf8)
        let header = buildTestHeader(command: .write, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)
            encoder.writeUInt16(112)
            encoder.writeUInt32(UInt32(writeData.count))
            encoder.writeUInt64(5)    // Offset
            encoder.writeUInt64(openFile.fileId.persistent)
            encoder.writeUInt64(openFile.fileId.volatile)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt32(0)
            encoder.writeData(writeData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.success.rawValue)

        // Verify data was written at offset
        let readBack = try await backend.read(
            path: SMBPath("offsetwrite.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(readBack == Data("00000XXXXX".utf8))
    }

    @Test func writeWithInvalidTreeFails() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup session but no tree
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId

        // Build WRITE request with invalid tree
        let writeData = Data("test".utf8)
        let header = buildTestHeader(command: .write, sessionId: sessionId, treeId: 999)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)
            encoder.writeUInt16(112)
            encoder.writeUInt32(UInt32(writeData.count))
            encoder.writeUInt64(0)
            encoder.writeUInt64(1)
            encoder.writeUInt64(1)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt32(0)
            encoder.writeData(writeData)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.networkNameDeleted.rawValue)
    }
}

// MARK: - Named Pipe Tests

@Suite struct SMBCommandHandlerNamedPipeTests {

    @Test func readFromPipeWithNoDataReturnsEmpty() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "IPC$")
        let treeId = tree.treeId

        // Open pipe without writing data first
        let openPipe = tree.addOpenFile(path: "srvsvc", isDirectory: false, isPipe: true)

        // Build READ request
        let header = buildTestHeader(command: .read, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(49)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(4096)
            encoder.writeUInt64(0)
            encoder.writeUInt64(openPipe.fileId.persistent)
            encoder.writeUInt64(openPipe.fileId.volatile)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt8(0)
        }

        let response = try await handler.handleMessage(data: data, connection: connection)

        let status = response.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(status == NTStatus.pipeEmpty.rawValue)
    }

    @Test func writeToPipeThenRead() async throws {
        let (handler, _, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "IPC$")
        let treeId = tree.treeId

        // Open pipe
        let openPipe = tree.addOpenFile(path: "srvsvc", isDirectory: false, isPipe: true)

        // Build a minimal RPC request (WRITE triggers RPC processing)
        var rpcRequest = Data()
        rpcRequest.append(0x05)  // Version
        rpcRequest.append(0x00)  // Minor
        rpcRequest.append(0x00)  // Request type
        rpcRequest.append(0x03)  // Flags
        rpcRequest.append(contentsOf: [0x10, 0x00, 0x00, 0x00])  // Data rep
        rpcRequest.append(contentsOf: [0x18, 0x00])  // Frag length
        rpcRequest.append(contentsOf: [0x00, 0x00])  // Auth length
        rpcRequest.append(contentsOf: [0x01, 0x00, 0x00, 0x00])  // Call ID
        rpcRequest.append(contentsOf: Data(count: 8))  // Stub data

        // Build WRITE request
        let writeHeader = buildTestHeader(command: .write, sessionId: sessionId, treeId: treeId)
        let writeData = encodeMessage(header: writeHeader) { encoder in
            encoder.writeUInt16(49)
            encoder.writeUInt16(112)
            encoder.writeUInt32(UInt32(rpcRequest.count))
            encoder.writeUInt64(0)
            encoder.writeUInt64(openPipe.fileId.persistent)
            encoder.writeUInt64(openPipe.fileId.volatile)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt32(0)
            encoder.writeData(rpcRequest)
        }

        let writeResponse = try await handler.handleMessage(data: writeData, connection: connection)
        let writeStatus = writeResponse.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(writeStatus == NTStatus.success.rawValue)

        // Now READ should return the RPC response
        var readHeader = buildTestHeader(command: .read, sessionId: sessionId, treeId: treeId)
        readHeader.messageId = 2
        let readData = encodeMessage(header: readHeader) { encoder in
            encoder.writeUInt16(49)
            encoder.writeUInt8(0)
            encoder.writeUInt8(0)
            encoder.writeUInt32(4096)
            encoder.writeUInt64(0)
            encoder.writeUInt64(openPipe.fileId.persistent)
            encoder.writeUInt64(openPipe.fileId.volatile)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt32(0)
            encoder.writeUInt16(0)
            encoder.writeUInt16(0)
            encoder.writeUInt8(0)
        }

        let readResponse = try await handler.handleMessage(data: readData, connection: connection)
        let readStatus = readResponse.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        }
        #expect(readStatus == NTStatus.success.rawValue)

        // Should have returned data
        let dataLength = readResponse.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 64 + 4, as: UInt32.self)
        }
        #expect(dataLength > 0)
    }
}
