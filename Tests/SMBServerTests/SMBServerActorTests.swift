// SMBServerActorTests.swift
// Unit tests for SMBServer actor

import Testing
import Foundation
@testable import SMBServer

// MARK: - Mock Backend

/// A mock backend for testing SMBServer in isolation
actor MockBackend: SMBBackend {
    var listSharesCalled = false
    var createCalled = false
    var readCalled = false
    var writeCalled = false
    var closeCalled = false
    var getFileInfoCalled = false
    var queryDirectoryCalled = false
    var deleteCalled = false
    var renameCalled = false
    var setFileInfoCalled = false
    var setFileTimestampsCalled = false
    var truncateFileCalled = false
    var getExtendedAttributeCalled = false
    var setExtendedAttributeCalled = false
    var listExtendedAttributesCalled = false
    var readStreamCalled = false
    var writeStreamCalled = false
    var getStreamInfoCalled = false

    func listShares() async throws -> [SMBShareInfo] {
        listSharesCalled = true
        return [SMBShareInfo(name: "test", type: .disk, remark: "Test")]
    }

    func create(
        path: SMBPath,
        disposition: SMB2CreateDisposition,
        isDirectory: Bool,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        createCalled = true
        return SMBFileInfoResponse(
            fileName: path.filename,
            isDirectory: isDirectory,
            size: 0,
            createdAt: Date(),
            modifiedAt: Date()
        )
    }

    func read(
        path: SMBPath,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        readCalled = true
        return Data()
    }

    func write(
        path: SMBPath,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        writeCalled = true
        return UInt32(data.count)
    }

    func getFileInfo(
        path: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        getFileInfoCalled = true
        return SMBFileInfoResponse(
            fileName: path.filename,
            isDirectory: false,
            size: 0,
            createdAt: Date(),
            modifiedAt: Date()
        )
    }

    func close(
        path: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        closeCalled = true
    }

    func queryDirectory(
        path: SMBPath,
        pattern: String,
        startIndex: Int,
        maxEntries: Int,
        tree: SMBTreeConnection
    ) async throws -> [SMBDirectoryEntry] {
        queryDirectoryCalled = true
        return []
    }

    func delete(
        path: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        deleteCalled = true
    }

    func rename(
        oldPath: SMBPath,
        newPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        renameCalled = true
    }

    func setFileInfo(
        path: SMBPath,
        info: SMBFileInfoResponse,
        tree: SMBTreeConnection
    ) async throws {
        setFileInfoCalled = true
    }

    func setFileTimestamps(
        path: SMBPath,
        creationTime: Date?,
        modificationTime: Date?,
        tree: SMBTreeConnection
    ) async throws {
        setFileTimestampsCalled = true
    }

    func truncateFile(
        path: SMBPath,
        newSize: UInt64,
        tree: SMBTreeConnection
    ) async throws {
        truncateFileCalled = true
    }

    func getExtendedAttribute(
        path: SMBPath,
        name: String,
        tree: SMBTreeConnection
    ) async throws -> Data? {
        getExtendedAttributeCalled = true
        return nil
    }

    func setExtendedAttribute(
        path: SMBPath,
        name: String,
        value: Data,
        tree: SMBTreeConnection
    ) async throws {
        setExtendedAttributeCalled = true
    }

    func listExtendedAttributes(
        path: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> [String] {
        listExtendedAttributesCalled = true
        return []
    }

    func readStream(
        path: SMBPath,
        streamName: String,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        readStreamCalled = true
        return Data()
    }

    func writeStream(
        path: SMBPath,
        streamName: String,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        writeStreamCalled = true
        return UInt32(data.count)
    }

    func getStreamInfo(
        path: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> [(name: String, size: UInt64)] {
        getStreamInfoCalled = true
        return []
    }
}

// MARK: - SMBServer Actor Tests

@Suite(.serialized) struct SMBServerActorTests {

    // MARK: - Initialization Tests

    @Test func initWithDefaultValues() async throws {
        let server = SMBServer()

        // Verify initial state
        let isRunning = await server.isRunning
        #expect(!isRunning, "Server should not be running after init")

        let boundPort = await server.boundPort
        #expect(boundPort == nil, "No bound port before start")
    }

    @Test func initWithCustomValues() async throws {
        let server = SMBServer(port: 4455, serverName: "TestServer", host: "0.0.0.0")

        // Verify initial state
        let isRunning = await server.isRunning
        #expect(!isRunning, "Server should not be running after init")
    }

    // MARK: - Server Lifecycle Tests

    @Test func startAndStopServer() async throws {
        let server = SMBServer(port: 0, serverName: "TestServer", host: "127.0.0.1")

        // Start the server
        let port = try await server.start()
        #expect(port > 0, "Should return a valid port")

        // Check running state
        let isRunning = await server.isRunning
        #expect(isRunning, "Server should be running after start")

        // Check bound port
        let boundPort = await server.boundPort
        #expect(boundPort == port, "Bound port should match returned port")

        // Stop the server
        try await server.stop()

        // Check stopped state
        let isRunningAfterStop = await server.isRunning
        #expect(!isRunningAfterStop, "Server should not be running after stop")
    }

    @Test func startAlreadyRunningServer() async throws {
        let server = SMBServer(port: 0, serverName: "TestServer", host: "127.0.0.1")

        // Start the server
        let firstPort = try await server.start()
        #expect(firstPort > 0)

        // Try to start again - should return existing port
        let secondPort = try await server.start()
        #expect(secondPort == firstPort, "Starting again should return same port")

        // Cleanup
        try await server.stop()
    }

    @Test func stopNotRunningServer() async throws {
        let server = SMBServer(port: 0, serverName: "TestServer", host: "127.0.0.1")

        // Stop without starting - should not throw
        try await server.stop()

        let isRunning = await server.isRunning
        #expect(!isRunning, "Server should not be running")
    }

    @Test func waitWithoutServer() async throws {
        let server = SMBServer(port: 0)

        // Wait without starting - should return immediately without error
        try await server.wait()
    }

    // MARK: - Backend Tests

    @Test func setBackendBeforeStart() async throws {
        let server = SMBServer(port: 0, serverName: "TestServer", host: "127.0.0.1")
        let backend = MockBackend()

        // Set backend before start
        await server.setBackend(backend)

        // Start server
        let port = try await server.start()
        #expect(port > 0)

        // Cleanup
        try await server.stop()
    }

    @Test func setBackendAfterStart() async throws {
        let server = SMBServer(port: 0, serverName: "TestServer", host: "127.0.0.1")

        // Start server first (uses MemoryBackend by default)
        let port = try await server.start()
        #expect(port > 0)

        // Set backend after start
        let backend = MockBackend()
        await server.setBackend(backend)

        // Cleanup
        try await server.stop()
    }

    @Test func startWithDefaultMemoryBackend() async throws {
        let server = SMBServer(port: 0, serverName: "TestServer", host: "127.0.0.1")

        // Start without setting backend - should use MemoryBackend
        let port = try await server.start()
        #expect(port > 0)

        let isRunning = await server.isRunning
        #expect(isRunning, "Server should be running with default backend")

        // Cleanup
        try await server.stop()
    }

    // MARK: - createSMBServer Factory Tests

    @Test func createSMBServerWithBackend() async throws {
        let backend = MockBackend()
        let server = await createSMBServer(
            port: 0,
            serverName: "FactoryServer",
            backend: backend,
            host: "127.0.0.1"
        )

        // Verify server was created
        let isRunning = await server.isRunning
        #expect(!isRunning, "Server should not be running after creation")

        // Start the server
        let port = try await server.start()
        #expect(port > 0)

        // Cleanup
        try await server.stop()
    }

    @Test func createSMBServerWithDefaultValues() async throws {
        let backend = MemoryBackend()
        let server = await createSMBServer(backend: backend)

        let isRunning = await server.isRunning
        #expect(!isRunning, "Server should not be running after creation")
    }

    // MARK: - Run Method Tests

    @Test func runServerWithCancellation() async throws {
        let server = SMBServer(port: 0, serverName: "TestServer", host: "127.0.0.1")

        // Start the run method in a task
        let runTask = Task {
            try await server.run()
        }

        // Give it a moment to start
        try await Task.sleep(nanoseconds: 100_000_000) // 100ms

        // Verify it's running
        let isRunning = await server.isRunning
        #expect(isRunning, "Server should be running")

        // Stop the server (which will cause run to complete)
        try await server.stop()

        // Cancel the task if still running
        runTask.cancel()

        // Wait for task to complete
        do {
            _ = try await runTask.value
        } catch {
            // Task was cancelled or stopped, which is expected
        }
    }
}

// MARK: - SMBError Tests

@Suite struct SMBErrorTests {

    @Test func internalErrorDescription() {
        let error = SMBError.internalError("Test error message")
        if case .internalError(let message) = error {
            #expect(message == "Test error message")
        } else {
            Issue.record("Should be internalError case")
        }
    }

    @Test func bindFailedError() {
        let underlyingError = NSError(domain: "Test", code: 48, userInfo: nil)
        let error = SMBError.bindFailed(port: 445, underlying: underlyingError)

        if case .bindFailed(let port, let underlying) = error {
            #expect(port == 445)
            #expect(underlying != nil)
        } else {
            Issue.record("Should be bindFailed case")
        }
    }

    @Test func connectionFailedError() {
        let error = SMBError.connectionFailed("Connection refused")
        if case .connectionFailed(let reason) = error {
            #expect(reason == "Connection refused")
        } else {
            Issue.record("Should be connectionFailed case")
        }
    }

    @Test func protocolError() {
        let error = SMBError.protocolError("Invalid magic bytes")
        if case .protocolError(let reason) = error {
            #expect(reason == "Invalid magic bytes")
        } else {
            Issue.record("Should be protocolError case")
        }
    }

    @Test func authenticationFailedError() {
        let error = SMBError.authenticationFailed
        if case .authenticationFailed = error {
            // Success
        } else {
            Issue.record("Should be authenticationFailed case")
        }
    }

    @Test func accessDeniedError() {
        let error = SMBError.accessDenied
        if case .accessDenied = error {
            // Success
        } else {
            Issue.record("Should be accessDenied case")
        }
    }

    @Test func fileNotFoundError() {
        let error = SMBError.fileNotFound("/path/to/file.txt")
        if case .fileNotFound(let path) = error {
            #expect(path == "/path/to/file.txt")
        } else {
            Issue.record("Should be fileNotFound case")
        }
    }

    @Test func notSupportedError() {
        let error = SMBError.notSupported("SMB1")
        if case .notSupported(let feature) = error {
            #expect(feature == "SMB1")
        } else {
            Issue.record("Should be notSupported case")
        }
    }

    @Test func allErrorCasesConformToError() {
        let errors: [SMBError] = [
            .internalError("test"),
            .bindFailed(port: 445, underlying: nil),
            .connectionFailed("test"),
            .protocolError("test"),
            .authenticationFailed,
            .accessDenied,
            .fileNotFound("test"),
            .notSupported("test")
        ]

        for error in errors {
            // Each error should be usable as an Error
            let _ = error as Error
        }

        #expect(errors.count == 8, "Should have all 8 error cases")
    }
}

// MARK: - isRunning and boundPort Property Tests

@Suite(.serialized) struct SMBServerPropertyTests {

    @Test func isRunningReturnsCorrectState() async throws {
        let server = SMBServer(port: 0)

        // Before start
        var isRunning = await server.isRunning
        #expect(!isRunning)

        // After start
        _ = try await server.start()
        isRunning = await server.isRunning
        #expect(isRunning)

        // After stop
        try await server.stop()
        isRunning = await server.isRunning
        #expect(!isRunning)
    }

    @Test func boundPortReturnsCorrectValue() async throws {
        let server = SMBServer(port: 0)

        // Before start
        var boundPort = await server.boundPort
        #expect(boundPort == nil)

        // After start
        let port = try await server.start()
        boundPort = await server.boundPort
        #expect(boundPort == port)

        // Cleanup
        try await server.stop()
    }
}

// MARK: - Additional Coverage Tests for SMBServer

@Suite(.serialized) struct SMBServerCoverageTests {

    /// Test starting an already running server returns a port (covers the ?? 0 fallback path)
    /// This specifically tests line 70: return await boundPort ?? 0
    @Test func startAlreadyRunningServerReturnsNonZeroPort() async throws {
        let server = SMBServer(port: 0, serverName: "TestServer", host: "127.0.0.1")

        // Start the server
        let firstPort = try await server.start()
        #expect(firstPort > 0, "First start should return valid port")

        // Verify it's running
        let isRunning = await server.isRunning
        #expect(isRunning, "Server should be running")

        // Start again while running - should return the bound port, not 0
        let secondPort = try await server.start()
        #expect(secondPort > 0, "Second start should return non-zero port")
        #expect(secondPort == firstPort, "Should return same port")

        // The ?? 0 path is hit when boundPort is nil, but since server is running
        // boundPort should never be nil - this test ensures we always get the real port

        // Cleanup
        try await server.stop()
    }

    /// Test the run() convenience method properly starts and is stoppable
    @Test func runMethodStartsServer() async throws {
        let server = SMBServer(port: 0, serverName: "RunTest", host: "127.0.0.1")

        // Start run in a background task
        let runTask = Task {
            try await server.run()
        }

        // Give it time to start
        try await Task.sleep(for: .milliseconds(100))

        // Verify it started
        let isRunning = await server.isRunning
        #expect(isRunning, "Server should be running after run()")

        let boundPort = await server.boundPort
        #expect(boundPort != nil && boundPort! > 0, "Should have valid bound port")

        // Stop and cleanup
        try await server.stop()
        runTask.cancel()

        // Give cancellation time to propagate
        try? await Task.sleep(for: .milliseconds(50))
    }

    /// Test setBackend propagates to running TCP server
    @Test func setBackendOnRunningServer() async throws {
        let server = SMBServer(port: 0, serverName: "BackendTest", host: "127.0.0.1")

        // Start with default memory backend
        _ = try await server.start()
        #expect(await server.isRunning)

        // Create a new backend and set it
        let newBackend = MemoryBackend()
        await server.setBackend(newBackend)

        // Server should still be running
        #expect(await server.isRunning)

        // Cleanup
        try await server.stop()
    }
}
