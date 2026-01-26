// AFPWebDAVBackendTests.swift
// WebDAVServerTests
//
// Unit tests for AFPWebDAVBackend with full coverage

import Testing
import Foundation
@testable import WebDAVServer
@testable import AFPProtocol
@testable import Utilities
@testable import Shared

// MARK: - Test Suite

@Suite(.serialized) struct AFPWebDAVBackendTests {

    // MARK: - Helper to create test backend with mock

    /// Create a backend with real AFPClient using mock transport
    func createBackend(readOnly: Bool = false) async -> (AFPWebDAVBackend, MockAFPTransport) {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let backend = AFPWebDAVBackend(client: client, readOnly: readOnly)
        return (backend, transport)
    }

    /// Setup standard mock transport with volumes and files
    func setupMockTransport(_ transport: MockAFPTransport) async {
        // Configure server status
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(
                serverName: "TestServer",
                machineType: "Macintosh",
                versions: ["AFP2.1", "AFP2.2"],
                uams: ["No User Authent", "Cleartxt Passwrd"]
            )
        )

        // Login response (command 18)
        await transport.setCommandResponse(18, result: .success(Data()))
    }

    // MARK: - Connection Tests

    @Test func afpBackendConnectWithUsernamePassword() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        try await backend.connect(username: "testuser", password: "testpass")

        let connected = await backend.connected
        #expect(connected == true)
    }

    @Test func afpBackendConnectAsGuest() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        try await backend.connect(username: nil, password: nil)

        let connected = await backend.connected
        #expect(connected == true)
    }

    @Test func afpBackendConnectInReadOnlyMode() async throws {
        let (backend, transport) = await createBackend(readOnly: true)
        await setupMockTransport(transport)

        try await backend.connect(username: "user", password: "pass")

        let connected = await backend.connected
        #expect(connected == true)
    }

    @Test func afpBackendEnsureConnectedWithMatchingCredentials() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        try await backend.connect(username: "user", password: "pass")

        try await backend.ensureConnected(username: "user", password: "pass")

        let connected = await backend.connected
        #expect(connected == true)
    }

    @Test func afpBackendEnsureConnectedWithMismatchedCredentials() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        try await backend.connect(username: "user", password: "pass")

        await #expect(throws: WebDAVError.self) {
            try await backend.ensureConnected(username: "other", password: "different")
        }
    }

    @Test func afpBackendEnsureConnectedWhenNotConnected() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        try await backend.ensureConnected(username: "user", password: "pass")

        let connected = await backend.connected
        #expect(connected == true)
    }

    // MARK: - getInfo Tests

    @Test func afpBackendGetInfoForRoot() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        let info = try await backend.getInfo(path: "/")

        #expect(info.isDirectory == true)
        #expect(info.displayName == "")
        #expect(info.etag == "root")
    }

    @Test func afpBackendGetInfoForVolumeRoot() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        try await backend.connect(username: nil, password: nil)

        let info = try await backend.getInfo(path: "/TestVol")

        #expect(info.isDirectory == true)
        #expect(info.displayName == "TestVol")
        #expect(info.etag == "vol-TestVol")
    }

    @Test func afpBackendGetInfoForFile() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let fileParamsResponse = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 1024,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParamsResponse))

        try await backend.connect(username: nil, password: nil)

        let info = try await backend.getInfo(path: "/TestVol/test.txt")

        #expect(info.isDirectory == false)
        #expect(info.displayName == "test.txt")
        #expect(info.size == 1024)
    }

    @Test func afpBackendGetInfoForNonExistentPath() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        await transport.setCommandResponse(34, result: .failure(AFPError.afpError(code: -5018)))

        try await backend.connect(username: nil, password: nil)

        // AFP errors are propagated up - the backend doesn't always translate to WebDAV errors
        await #expect(throws: (any Error).self) {
            _ = try await backend.getInfo(path: "/TestVol/nonexistent.txt")
        }
    }

    @Test func afpBackendGetInfoForRootWithNoVolumeName() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        let info = try await backend.getInfo(path: "")

        #expect(info.isDirectory == true)
    }

    // MARK: - readFile Tests

    @Test func afpBackendReadFileSuccess() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 5,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        let openForkResponse = MockAFPTransport.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        let fileContent = Data("Hello".utf8)
        await transport.setCommandResponse(27, result: .success(fileContent))

        await transport.setCommandResponse(4, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let data = try await backend.readFile(path: "/TestVol/test.txt")

        #expect(data == Data("Hello".utf8))
    }

    @Test func afpBackendReadFileFromRootThrowsBadRequest() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.readFile(path: "/")
        }
    }

    @Test func afpBackendReadDirectoryThrowsBadRequest() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let dirParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "TestDir",
            isDirectory: true,
            nodeID: 100,
            dataForkLength: 0,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(dirParams))

        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.readFile(path: "/TestVol/TestDir")
        }
    }

    // MARK: - writeFile Tests

    @Test func afpBackendWriteFileInReadOnlyModeThrowsForbidden() async throws {
        let (backend, transport) = await createBackend(readOnly: true)
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.writeFile(path: "/TestVol/test.txt", data: Data("test".utf8))
        }
    }

    @Test func afpBackendWriteFileToRootThrowsForbidden() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.writeFile(path: "/", data: Data("test".utf8))
        }
    }

    // MARK: - delete Tests

    @Test func afpBackendDeleteFile() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        await transport.setCommandResponse(8, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        try await backend.delete(path: "/TestVol/test.txt")

        let wasSent = await transport.wasCommandSent(8)
        #expect(wasSent)
    }

    @Test func afpBackendDeleteVolumeThrowsForbidden() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            try await backend.delete(path: "/TestVol")
        }
    }

    @Test func afpBackendDeleteInReadOnlyModeThrowsForbidden() async throws {
        let (backend, transport) = await createBackend(readOnly: true)
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            try await backend.delete(path: "/TestVol/test.txt")
        }
    }

    // MARK: - createDirectory Tests

    @Test func afpBackendCreateDirectory() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        var createDirResponse = Data()
        createDirResponse.append(contentsOf: withUnsafeBytes(of: UInt32(500).bigEndian) { Array($0) })
        await transport.setCommandResponse(6, result: .success(createDirResponse))

        try await backend.connect(username: nil, password: nil)

        try await backend.createDirectory(path: "/TestVol/NewDir")

        let wasSent = await transport.wasCommandSent(6)
        #expect(wasSent)
    }

    @Test func afpBackendCreateDirectoryAtRootThrowsForbidden() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            try await backend.createDirectory(path: "/")
        }
    }

    @Test func afpBackendCreateDirectoryAsVolumeThrowsForbidden() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            try await backend.createDirectory(path: "/NewVolume")
        }
    }

    @Test func afpBackendCreateDirectoryInReadOnlyModeThrowsForbidden() async throws {
        let (backend, transport) = await createBackend(readOnly: true)
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            try await backend.createDirectory(path: "/TestVol/NewDir")
        }
    }

    // MARK: - copy Tests

    @Test func afpBackendCopyInReadOnlyModeThrowsForbidden() async throws {
        let (backend, transport) = await createBackend(readOnly: true)
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.copy(from: "/TestVol/src.txt", to: "/TestVol/dst.txt", overwrite: true)
        }
    }

    // MARK: - move Tests

    @Test func afpBackendMoveVolumeThrowsForbidden() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.move(from: "/Vol1", to: "/Vol2", overwrite: true)
        }
    }

    @Test func afpBackendMoveInReadOnlyModeThrowsForbidden() async throws {
        let (backend, transport) = await createBackend(readOnly: true)
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.move(from: "/TestVol/src.txt", to: "/TestVol/dst.txt", overwrite: true)
        }
    }

    // MARK: - listProperties Tests

    @Test func afpBackendListPropertiesForRoot() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        var getParamsResponse = Data()
        getParamsResponse.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        getParamsResponse.append(0x01)
        getParamsResponse.append(0x00)
        getParamsResponse.append(0x07)
        getParamsResponse.append(contentsOf: "TestVol".data(using: .macOSRoman)!)
        await transport.setCommandResponse(16, result: .success(getParamsResponse))

        try await backend.connect(username: nil, password: nil)

        let entries = try await backend.listProperties(path: "/", depth: 1)

        #expect(entries.count >= 1)
        #expect(entries[0].isDirectory == true)
    }

    @Test func afpBackendListPropertiesForRootDepthZero() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        let entries = try await backend.listProperties(path: "/", depth: 0)

        #expect(entries.count == 1)
        #expect(entries[0].isDirectory == true)
    }

    @Test func afpBackendListPropertiesForVolumeRoot() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        var enumResponse = Data()
        enumResponse.append(contentsOf: withUnsafeBytes(of: UInt16(0x03FF).bigEndian) { Array($0) })
        enumResponse.append(contentsOf: withUnsafeBytes(of: UInt16(0x03FF).bigEndian) { Array($0) })
        enumResponse.append(contentsOf: withUnsafeBytes(of: UInt16(0).bigEndian) { Array($0) })
        await transport.setCommandResponse(9, result: .success(enumResponse))

        try await backend.connect(username: nil, password: nil)

        let entries = try await backend.listProperties(path: "/TestVol", depth: 1)

        #expect(entries.count >= 1)
        #expect(entries[0].displayName == "TestVol")
    }

    // MARK: - getAppleExtendedAttribute Tests

    @Test func afpBackendGetAppleExtendedAttributeFinderInfo() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 100,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        let data = try await backend.getAppleExtendedAttribute(path: "/TestVol/test.txt", name: "com.apple.FinderInfo")

        #expect(data != nil)
        #expect(data?.count == 32)
    }

    @Test func afpBackendGetAppleExtendedAttributeResourceFork() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 100,
            resourceForkLength: 50
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        let openForkResponse = MockAFPTransport.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        let resourceData = Data(repeating: 0xAB, count: 50)
        await transport.setCommandResponse(27, result: .success(resourceData))

        await transport.setCommandResponse(4, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let data = try await backend.getAppleExtendedAttribute(path: "/TestVol/test.txt", name: "com.apple.ResourceFork")

        #expect(data != nil)
        #expect(data?.count == 50)
    }

    @Test func afpBackendGetAppleExtendedAttributeUnknown() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 100,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        let data = try await backend.getAppleExtendedAttribute(path: "/TestVol/test.txt", name: "com.apple.Unknown")

        #expect(data == nil)
    }

    @Test func afpBackendGetAppleExtendedAttributeForRootReturnsNil() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        let data = try await backend.getAppleExtendedAttribute(path: "/", name: "com.apple.FinderInfo")

        #expect(data == nil)
    }

    @Test func afpBackendGetAppleExtendedAttributeForVolumeRootReturnsNil() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        let data = try await backend.getAppleExtendedAttribute(path: "/TestVol", name: "com.apple.FinderInfo")

        #expect(data == nil)
    }

    // MARK: - setAppleExtendedAttribute Tests

    @Test func afpBackendSetAppleExtendedAttributeFinderInfo() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        await transport.setCommandResponse(35, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let finderInfo = Data(repeating: 0xAA, count: 32)
        try await backend.setAppleExtendedAttribute(path: "/TestVol/test.txt", name: "com.apple.FinderInfo", value: finderInfo)

        let wasSent = await transport.wasCommandSent(35)
        #expect(wasSent)
    }

    @Test func afpBackendSetAppleExtendedAttributeInReadOnlyModeThrowsForbidden() async throws {
        let (backend, transport) = await createBackend(readOnly: true)
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            try await backend.setAppleExtendedAttribute(path: "/TestVol/test.txt", name: "com.apple.FinderInfo", value: Data(count: 32))
        }
    }

    @Test func afpBackendSetAppleExtendedAttributeForRootThrowsForbidden() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            try await backend.setAppleExtendedAttribute(path: "/", name: "com.apple.FinderInfo", value: Data(count: 32))
        }
    }

    @Test func afpBackendSetAppleExtendedAttributeFinderInfoTooShort() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        try await backend.connect(username: nil, password: nil)

        let shortFinderInfo = Data(repeating: 0xAA, count: 10)
        try await backend.setAppleExtendedAttribute(path: "/TestVol/test.txt", name: "com.apple.FinderInfo", value: shortFinderInfo)

        let wasSent = await transport.wasCommandSent(35)
        #expect(wasSent == false)
    }

// MARK: - readFileRange Tests

    @Test func afpBackendReadFileRangeSuccess() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 100,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        let openForkResponse = MockAFPTransport.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // File content for range
        let rangeContent = Data("World".utf8)
        await transport.setCommandResponse(27, result: .success(rangeContent))

        await transport.setCommandResponse(4, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let data = try await backend.readFileRange(path: "/TestVol/test.txt", start: 6, end: 10)

        #expect(data == Data("World".utf8))
    }

    @Test func afpBackendReadFileRangeFromRootThrowsBadRequest() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.readFileRange(path: "/", start: 0, end: 10)
        }
    }

    @Test func afpBackendReadFileRangeDirectoryThrowsBadRequest() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let dirParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "TestDir",
            isDirectory: true,
            nodeID: 100,
            dataForkLength: 0,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(dirParams))

        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.readFileRange(path: "/TestVol/TestDir", start: 0, end: 10)
        }
    }

    @Test func afpBackendReadFileRangeStartBeyondFileSize() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 10,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        let data = try await backend.readFileRange(path: "/TestVol/test.txt", start: 100, end: 200)

        #expect(data.isEmpty)
    }

    // MARK: - writeFile Success Tests

    @Test func afpBackendWriteFileCreatesNewFile() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // File doesn't exist
        await transport.setCommandResponse(34, result: .failure(AFPError.afpError(code: -5018)))

        // Create file response
        await transport.setCommandResponse(5, result: .success(Data()))

        // Open fork
        let openForkResponse = MockAFPTransport.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // Write response
        var writeResponse = Data()
        writeResponse.append(contentsOf: withUnsafeBytes(of: Int32(5).bigEndian) { Array($0) })
        await transport.setWriteResponse(33, result: .success(writeResponse))

        // Flush fork
        await transport.setCommandResponse(3, result: .success(Data()))

        // Close fork
        await transport.setCommandResponse(4, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let created = try await backend.writeFile(path: "/TestVol/test.txt", data: Data("Hello".utf8))

        #expect(created == true)
        let wasSent = await transport.wasCommandSent(5)  // FPCreateFile
        #expect(wasSent)
    }

    @Test func afpBackendWriteFileOverwritesExisting() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // File exists
        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 10,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        // Open fork
        let openForkResponse = MockAFPTransport.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // Write response
        var writeResponse = Data()
        writeResponse.append(contentsOf: withUnsafeBytes(of: Int32(5).bigEndian) { Array($0) })
        await transport.setWriteResponse(33, result: .success(writeResponse))

        // Flush fork
        await transport.setCommandResponse(3, result: .success(Data()))

        // Close fork
        await transport.setCommandResponse(4, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let created = try await backend.writeFile(path: "/TestVol/test.txt", data: Data("Hello".utf8))

        #expect(created == false)
    }

    // MARK: - createDirectoryIfNotExists Tests

    @Test func afpBackendCreateDirectoryIfNotExistsCreatesNew() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // Directory doesn't exist
        await transport.setCommandResponse(34, result: .failure(AFPError.afpError(code: -5018)))

        // Create directory response
        var createDirResponse = Data()
        createDirResponse.append(contentsOf: withUnsafeBytes(of: UInt32(500).bigEndian) { Array($0) })
        await transport.setCommandResponse(6, result: .success(createDirResponse))

        try await backend.connect(username: nil, password: nil)

        let created = try await backend.createDirectoryIfNotExists(path: "/TestVol/NewDir", overwrite: false)

        #expect(created == true)
    }

    @Test func afpBackendCreateDirectoryIfNotExistsAlreadyExists() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // Directory already exists
        let dirParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "ExistingDir",
            isDirectory: true,
            nodeID: 100,
            dataForkLength: 0,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(dirParams))

        try await backend.connect(username: nil, password: nil)

        let created = try await backend.createDirectoryIfNotExists(path: "/TestVol/ExistingDir", overwrite: false)

        #expect(created == false)
    }

    @Test func afpBackendCreateDirectoryIfNotExistsFileExistsNoOverwrite() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // File exists at that path (not directory)
        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 10,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.createDirectoryIfNotExists(path: "/TestVol/test.txt", overwrite: false)
        }
    }

    @Test func afpBackendCreateDirectoryIfNotExistsFileExistsWithOverwrite() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // File exists at that path (not directory)
        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 10,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        // Delete response
        await transport.setCommandResponse(8, result: .success(Data()))

        // Create directory response
        var createDirResponse = Data()
        createDirResponse.append(contentsOf: withUnsafeBytes(of: UInt32(500).bigEndian) { Array($0) })
        await transport.setCommandResponse(6, result: .success(createDirResponse))

        try await backend.connect(username: nil, password: nil)

        let created = try await backend.createDirectoryIfNotExists(path: "/TestVol/test.txt", overwrite: true)

        // Returns false because it replaced, not created new
        #expect(created == false)
        let deleteWasSent = await transport.wasCommandSent(8)
        #expect(deleteWasSent)
    }

    @Test func afpBackendCreateDirectoryIfNotExistsInReadOnlyModeThrowsForbidden() async throws {
        let (backend, transport) = await createBackend(readOnly: true)
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        await #expect(throws: WebDAVError.self) {
            _ = try await backend.createDirectoryIfNotExists(path: "/TestVol/NewDir", overwrite: false)
        }
    }

    // MARK: - copy Tests

    @Test func afpBackendCopyFileSuccess() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // Source file params (for readFile)
        let srcFileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "src.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 5,
            resourceForkLength: 0
        )

        // Destination file doesn't exist (for writeFile)
        let dstNotFoundError = AFPError.afpError(code: -5018)

        // Use pattern to return different responses
        // Note: Capturing mutable state requires a class wrapper for thread safety
        let callCounter = CallCounter()
        await transport.setDynamicCommandHandler(34) { _ in
            callCounter.increment()
            if callCounter.count == 1 {
                return .success(srcFileParams)
            } else {
                return .failure(dstNotFoundError)
            }
        }

        // Open fork for read
        let openForkResponse = MockAFPTransport.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // Read file content
        let fileContent = Data("Hello".utf8)
        await transport.setCommandResponse(27, result: .success(fileContent))

        // Close fork after read
        await transport.setCommandResponse(4, result: .success(Data()))

        // Create file for write
        await transport.setCommandResponse(5, result: .success(Data()))

        // Write response
        var writeResponse = Data()
        writeResponse.append(contentsOf: withUnsafeBytes(of: Int32(5).bigEndian) { Array($0) })
        await transport.setWriteResponse(33, result: .success(writeResponse))

        // Flush fork
        await transport.setCommandResponse(3, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let created = try await backend.copy(from: "/TestVol/src.txt", to: "/TestVol/dst.txt", overwrite: true)

        #expect(created == true)
    }

    // MARK: - move Tests

    @Test func afpBackendMoveSameDirectoryRename() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // Destination file doesn't exist
        await transport.setCommandResponse(34, result: .failure(AFPError.afpError(code: -5018)))

        // Rename response
        await transport.setCommandResponse(28, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let created = try await backend.move(from: "/TestVol/old.txt", to: "/TestVol/new.txt", overwrite: false)

        #expect(created == true)
        let renameWasSent = await transport.wasCommandSent(28)  // FPRename
        #expect(renameWasSent)
    }

    @Test func afpBackendMoveSameDirectoryRenameWithOverwrite() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // Destination file exists (for overwrite check)
        let dstFileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "new.txt",
            isDirectory: false,
            nodeID: 200,
            dataForkLength: 10,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(dstFileParams))

        // Delete destination
        await transport.setCommandResponse(8, result: .success(Data()))

        // Rename response
        await transport.setCommandResponse(28, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let created = try await backend.move(from: "/TestVol/old.txt", to: "/TestVol/new.txt", overwrite: true)

        #expect(created == false)  // Overwrote existing
        let deleteWasSent = await transport.wasCommandSent(8)
        #expect(deleteWasSent)
    }

    // MARK: - listProperties Tests

    @Test func afpBackendListPropertiesForDirectoryWithChildren() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // Get info for the directory
        let dirParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "MyDir",
            isDirectory: true,
            nodeID: 100,
            dataForkLength: 0,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(dirParams))

        // Enumerate children
        let items = [
            MockAFPTransport.FileItem(name: "file1.txt", isDirectory: false, nodeID: 101, dataForkLength: 100),
            MockAFPTransport.FileItem(name: "file2.txt", isDirectory: false, nodeID: 102, dataForkLength: 200),
            MockAFPTransport.FileItem(name: "SubDir", isDirectory: true, nodeID: 103)
        ]
        let enumResponse = MockAFPTransport.makeEnumerateResponse(items: items)
        await transport.setCommandResponse(9, result: .success(enumResponse))

        try await backend.connect(username: nil, password: nil)

        let entries = try await backend.listProperties(path: "/TestVol/MyDir", depth: 1)

        // Should include directory itself + 3 children
        #expect(entries.count == 4)
        #expect(entries[0].displayName == "MyDir")
        #expect(entries[0].isDirectory == true)
    }

    @Test func afpBackendListPropertiesForFileDepthZero() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 1024,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        let entries = try await backend.listProperties(path: "/TestVol/test.txt", depth: 0)

        #expect(entries.count == 1)
        #expect(entries[0].isDirectory == false)
        #expect(entries[0].size == 1024)
    }

    // MARK: - setAppleExtendedAttribute ResourceFork Tests

    @Test func afpBackendSetAppleExtendedAttributeResourceFork() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // Open fork for resource fork
        let openForkResponse = MockAFPTransport.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // Write response
        var writeResponse = Data()
        writeResponse.append(contentsOf: withUnsafeBytes(of: Int32(50).bigEndian) { Array($0) })
        await transport.setWriteResponse(33, result: .success(writeResponse))

        // Flush fork
        await transport.setCommandResponse(3, result: .success(Data()))

        // Close fork
        await transport.setCommandResponse(4, result: .success(Data()))

        try await backend.connect(username: nil, password: nil)

        let resourceForkData = Data(repeating: 0xAB, count: 50)
        try await backend.setAppleExtendedAttribute(path: "/TestVol/test.txt", name: "com.apple.ResourceFork", value: resourceForkData)

        let openForkWasSent = await transport.wasCommandSent(26)
        #expect(openForkWasSent)
    }

    @Test func afpBackendSetAppleExtendedAttributeUnknown() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        try await backend.connect(username: nil, password: nil)

        // Unknown attribute should just log a warning, not throw
        try await backend.setAppleExtendedAttribute(path: "/TestVol/test.txt", name: "com.apple.Unknown", value: Data(count: 32))

        // No AFP commands should be sent for unknown attributes
        let setParamsWasSent = await transport.wasCommandSent(35)
        #expect(setParamsWasSent == false)
    }

    // MARK: - Nested Path Resolution Tests

    @Test func afpBackendNestedPathResolution() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // Each directory in path needs to be resolved
        let dir1Params = MockAFPTransport.makeFileDirParamsResponse(
            name: "dir1",
            isDirectory: true,
            nodeID: 100,
            dataForkLength: 0,
            resourceForkLength: 0
        )
        let dir2Params = MockAFPTransport.makeFileDirParamsResponse(
            name: "dir2",
            isDirectory: true,
            nodeID: 200,
            dataForkLength: 0,
            resourceForkLength: 0
        )
        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 300,
            dataForkLength: 100,
            resourceForkLength: 0
        )

        let callCounter = CallCounter()
        await transport.setDynamicCommandHandler(34) { _ in
            callCounter.increment()
            switch callCounter.count {
            case 1:
                return .success(dir1Params)
            case 2:
                return .success(dir2Params)
            default:
                return .success(fileParams)
            }
        }

        try await backend.connect(username: nil, password: nil)

        let info = try await backend.getInfo(path: "/TestVol/dir1/dir2/test.txt")

        #expect(info.displayName == "test.txt")
        #expect(info.size == 100)
    }

    @Test func afpBackendNestedPathNotFoundMidway() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // First directory exists but is a file, not directory
        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "dir1",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 0,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        // Should throw because dir1 is not a directory
        await #expect(throws: (any Error).self) {
            _ = try await backend.getInfo(path: "/TestVol/dir1/dir2/test.txt")
        }
    }

    // MARK: - Volume Cache Tests

    @Test func afpBackendVolumeOpenedOnlyOnce() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 100,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        // Access volume twice
        _ = try await backend.getInfo(path: "/TestVol/test.txt")
        _ = try await backend.getInfo(path: "/TestVol/test.txt")

        // Volume should only be opened once
        let openVolCount = await transport.commandCount(24)
        #expect(openVolCount == 1)
    }

    // MARK: - Error Propagation Tests

    @Test func afpBackendAccessDeniedError() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        await transport.setCommandResponse(34, result: .failure(AFPError.afpError(code: -5000)))

        try await backend.connect(username: nil, password: nil)

        await #expect(throws: AFPError.self) {
            _ = try await backend.getInfo(path: "/TestVol/protected.txt")
        }
    }

    @Test func afpBackendDiskFullError() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // File doesn't exist
        await transport.setCommandResponse(34, result: .failure(AFPError.afpError(code: -5018)))

        // Create succeeds
        await transport.setCommandResponse(5, result: .success(Data()))

        // Open fork succeeds
        let openForkResponse = MockAFPTransport.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // Write fails with disk full
        await transport.setWriteResponse(33, result: .failure(AFPError.afpError(code: -5008)))

        try await backend.connect(username: nil, password: nil)

        await #expect(throws: AFPError.self) {
            _ = try await backend.writeFile(path: "/TestVol/big.txt", data: Data(repeating: 0, count: 1000))
        }
    }

    @Test func afpBackendFileBusyError() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        await transport.setCommandResponse(8, result: .failure(AFPError.afpError(code: -5010)))

        try await backend.connect(username: nil, password: nil)

        await #expect(throws: AFPError.self) {
            try await backend.delete(path: "/TestVol/busy.txt")
        }
    }

    // MARK: - AppleDouble Path Tests

    @Test func afpBackendGetInfoForAppleDoubleFileWithMetadata() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // File with resource fork (has metadata)
        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 1024,
            resourceForkLength: 256  // Has resource fork = has metadata
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        let info = try await backend.getInfo(path: "/TestVol/._test.txt")

        #expect(info.displayName == "._test.txt")
        #expect(info.isDirectory == false)
        // AppleDouble size is calculated from metadata
        #expect(info.size > 0)
    }

    @Test func afpBackendGetInfoForAppleDoubleFileWithoutMetadata() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // File without resource fork and with zeroed FinderInfo (no metadata)
        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 1024,
            resourceForkLength: 0  // No resource fork
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        // Should throw notFound for AppleDouble file with no metadata
        await #expect(throws: WebDAVError.self) {
            _ = try await backend.getInfo(path: "/TestVol/._test.txt")
        }
    }

    @Test func afpBackendReadAppleDoubleFileNotFound() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // Real file doesn't exist
        await transport.setCommandResponse(34, result: .failure(AFPError.afpError(code: -5018)))

        try await backend.connect(username: nil, password: nil)

        await #expect(throws: (any Error).self) {
            _ = try await backend.readFile(path: "/TestVol/._nonexistent.txt")
        }
    }

    // MARK: - Special Characters Tests

    @Test func afpBackendHandlesSpacesInPath() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "My Volume")
        ))

        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "my file.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 100,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        let info = try await backend.getInfo(path: "/My Volume/my file.txt")

        #expect(info.displayName == "my file.txt")
    }

    @Test func afpBackendHandlesSpecialCharactersInName() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        // Test with typical special chars that might appear in filenames
        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "file-with_special.chars(1).txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 100,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        let info = try await backend.getInfo(path: "/TestVol/file-with_special.chars(1).txt")

        #expect(info.displayName == "file-with_special.chars(1).txt")
    }

    // MARK: - Empty Path Edge Cases

    @Test func afpBackendEmptyPathComponents() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)
        try await backend.connect(username: nil, password: nil)

        // Empty path should work as root
        let info = try await backend.getInfo(path: "")

        #expect(info.isDirectory == true)
    }

    @Test func afpBackendTrailingSlashHandling() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let dirParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "MyDir",
            isDirectory: true,
            nodeID: 100,
            dataForkLength: 0,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(dirParams))

        try await backend.connect(username: nil, password: nil)

        let info = try await backend.getInfo(path: "/TestVol/MyDir/")

        #expect(info.isDirectory == true)
    }

    // MARK: - Resource Fork Zero Length Test

    @Test func afpBackendGetResourceForkReturnsNilWhenZeroLength() async throws {
        let (backend, transport) = await createBackend()
        await setupMockTransport(transport)

        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let fileParams = MockAFPTransport.makeFileDirParamsResponse(
            name: "test.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 100,
            resourceForkLength: 0  // No resource fork
        )
        await transport.setCommandResponse(34, result: .success(fileParams))

        try await backend.connect(username: nil, password: nil)

        let data = try await backend.getAppleExtendedAttribute(path: "/TestVol/test.txt", name: "com.apple.ResourceFork")

        #expect(data == nil)
    }
}

// MARK: - MockAFPTransport Extensions

extension MockAFPTransport {
    func setServerStatus(_ data: Data) async {
        serverStatusData = data
    }

    func setConnectError(_ error: Error?) async {
        connectError = error
    }

    func setCommandResponse(_ command: UInt8, result: Result<Data, Error>) async {
        commandResponses[command] = result
    }

    func setWriteResponse(_ command: UInt8, result: Result<Data, Error>) async {
        writeResponses[command] = result
    }

    func setDynamicCommandHandler(_ command: UInt8, handler: @escaping (Data) -> Result<Data, Error>) async {
        dynamicCommandHandlers[command] = handler
    }
}

// MARK: - Test Helpers

/// Thread-safe call counter for dynamic handler tests
final class CallCounter: @unchecked Sendable {
    private var _count = 0
    private let lock = NSLock()

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return _count
    }

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        _count += 1
    }
}
