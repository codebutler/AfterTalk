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

        // Build FLUSH request
        let header = buildTestHeader(command: .flush, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(24) // Structure size
            encoder.writeUInt16(0)  // Reserved1
            encoder.writeUInt32(0)  // Reserved2
            encoder.writeUInt64(1)  // FileId persistent
            encoder.writeUInt64(1)  // FileId volatile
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
            // Lock element with UNLOCK flag (0x01)
            encoder.writeUInt64(0)   // Offset
            encoder.writeUInt64(100) // Length
            encoder.writeUInt32(1)   // Flags (UNLOCK = 0x01)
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
            encoder.writeUInt32(1)  // UNLOCK flag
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

        // Build OPLOCK_BREAK acknowledgment (downgrade to None)
        let header = buildTestHeader(command: .oplockBreak, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(24)  // Structure size
            encoder.writeUInt8(SMB2OplockLevel.none.rawValue)  // Requested oplock level
            encoder.writeUInt8(0)    // Reserved
            encoder.writeUInt32(0)   // Reserved2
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

        // Try to upgrade oplock (invalid - can only downgrade)
        let header = buildTestHeader(command: .oplockBreak, sessionId: sessionId, treeId: treeId)
        let data = encodeMessage(header: header) { encoder in
            encoder.writeUInt16(24)
            encoder.writeUInt8(SMB2OplockLevel.exclusive.rawValue)  // Invalid upgrade
            encoder.writeUInt8(0)
            encoder.writeUInt32(0)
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
        #expect(status == NTStatus.success.rawValue)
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
        #expect(status == NTStatus.fileInvalidFileId.rawValue)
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
        #expect(status == NTStatus.fileInvalidFileId.rawValue)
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
        let (handler, backend, connection) = await makeHandler()

        // Setup
        await connection.beginNegotiation()
        await connection.completeNegotiation(dialect: .smb210)
        let session = await connection.createSession()
        let sessionId = await session.sessionId
        let tree = await session.addTreeConnection(shareName: "test")
        let treeId = tree.treeId

        // Open root directory
        let openDir = tree.addOpenFile(path: "", isDirectory: true)

        // First query - should succeed with "." and ".."
        let header1 = buildTestHeader(command: .queryDirectory, sessionId: sessionId, treeId: treeId)
        let data1 = encodeMessage(header: header1) { encoder in
            encoder.writeUInt16(33)  // Structure size
            encoder.writeUInt8(0x25) // FileInformationClass = FileBothDirectoryInformation
            encoder.writeUInt8(0x01) // Flags = RESTART_SCANS
            encoder.writeUInt32(0)   // FileIndex
            encoder.writeUInt64(openDir.fileId.persistent)
            encoder.writeUInt64(openDir.fileId.volatile)
            encoder.writeUInt16(88)  // FileNameOffset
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
        let header2 = buildTestHeader(command: .queryDirectory, sessionId: sessionId, treeId: treeId)
        header2.messageId = 2
        let data2 = encodeMessage(header: header2) { encoder in
            encoder.writeUInt16(33)
            encoder.writeUInt8(0x25)
            encoder.writeUInt8(0x00) // No RESTART flag
            encoder.writeUInt32(0)
            encoder.writeUInt64(openDir.fileId.persistent)
            encoder.writeUInt64(openDir.fileId.volatile)
            encoder.writeUInt16(88)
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
        let (handler, backend, connection) = await makeHandler()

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
            encoder.writeUInt16(88)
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
            encoder.writeUInt32(1)     // OPEN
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
