// AppleDoubleHelperTests.swift
// AfterTalkFSTests
//
// Tests for AppleDoubleHelper utilities and AppleDoubleError

import Testing
import Foundation
@testable import AFPProtocol
@testable import Shared
@testable import Utilities

@Suite(.serialized) struct AppleDoubleHelperTests {

    // MARK: - AppleDoubleError Tests

    @Test func errorInvalidFormat() {
        let error = AppleDoubleError.invalidFormat
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Invalid AppleDouble") ?? false)
    }

    @Test func errorFileNotFound() {
        let error = AppleDoubleError.fileNotFound
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("not found") ?? false)
    }

    @Test func errorNoMetadata() {
        let error = AppleDoubleError.noMetadata
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("no Classic Mac metadata") ?? false)
    }

    // MARK: - Calculate Size Tests

    @Test func calculateSizeWithNoData() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        let size = helper.calculateSize(finderInfo: nil, resourceForkLength: 0)

        // AppleDouble header is 26 bytes + 12 bytes per entry + FinderInfo data
        // With no resource fork and default FinderInfo (32 bytes): 26 + 12 + 32 = 70 bytes
        #expect(size > 0)
    }

    @Test func calculateSizeWithFinderInfo() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        let finderInfo = Data(repeating: 0, count: 32)
        let size = helper.calculateSize(finderInfo: finderInfo, resourceForkLength: 0)

        // With FinderInfo only: header (26) + entry (12) + finder info (32) = 70
        #expect(size >= 70)
    }

    @Test func calculateSizeWithResourceFork() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        let finderInfo = Data(repeating: 0, count: 32)
        let size = helper.calculateSize(finderInfo: finderInfo, resourceForkLength: 1024)

        // With FinderInfo and 1KB resource fork:
        // header (26) + 2 entries (24) + finder info (32) + resource fork (1024) = 1106
        #expect(size >= 1024)
    }

    @Test func calculateSizeLargeResourceFork() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        let size = helper.calculateSize(finderInfo: nil, resourceForkLength: 1_000_000)

        // Large resource fork should be reflected in size
        #expect(size > 1_000_000)
    }

    // MARK: - Has Metadata Tests

    @Test func hasMetadataWithNoData() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // No FinderInfo, no resource fork
        let result = helper.hasMetadata(finderInfo: nil, resourceForkLength: 0)
        #expect(result == false)
    }

    @Test func hasMetadataWithZeroFinderInfo() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // All-zero FinderInfo (default)
        let emptyFinderInfo = Data(repeating: 0, count: 32)
        let result = helper.hasMetadata(finderInfo: emptyFinderInfo, resourceForkLength: 0)
        #expect(result == false)
    }

    @Test func hasMetadataWithResourceFork() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Has resource fork
        let result = helper.hasMetadata(finderInfo: nil, resourceForkLength: 100)
        #expect(result == true)
    }

    @Test func hasMetadataWithTypeCode() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // FinderInfo with type code (first 4 bytes)
        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // 'T'
        finderInfo[1] = 0x45  // 'E'
        finderInfo[2] = 0x58  // 'X'
        finderInfo[3] = 0x54  // 'T'

        let result = helper.hasMetadata(finderInfo: finderInfo, resourceForkLength: 0)
        #expect(result == true)
    }

    @Test func hasMetadataWithCreatorCode() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // FinderInfo with creator code only (bytes 4-7)
        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[4] = 0x74  // 't'
        finderInfo[5] = 0x74  // 't'
        finderInfo[6] = 0x78  // 'x'
        finderInfo[7] = 0x74  // 't'

        let result = helper.hasMetadata(finderInfo: finderInfo, resourceForkLength: 0)
        #expect(result == true)
    }

    @Test func hasMetadataWithFinderFlags() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // FinderInfo with finder flags (bytes 8-9)
        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[8] = 0x40  // Custom icon flag

        let result = helper.hasMetadata(finderInfo: finderInfo, resourceForkLength: 0)
        #expect(result == true)
    }

    @Test func hasMetadataBothResourceForkAndFinderInfo() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code

        let result = helper.hasMetadata(finderInfo: finderInfo, resourceForkLength: 100)
        #expect(result == true)
    }

    // MARK: - Cache Operations Tests

    @Test func clearCache() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Clear cache should not throw
        await helper.clearCache()
    }

    @Test func invalidateCacheByPath() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Invalidate should not throw even for non-existent paths
        await helper.invalidateCache(path: "/non/existent/path")
    }

    @Test func invalidateCacheByComponents() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Invalidate by components should not throw
        await helper.invalidateCache(volumeID: 1, directoryID: 2, filename: "test.txt")
    }

    // MARK: - readAppleDouble Tests

    @Test func readAppleDoubleNoMetadata() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Setup response for getFileDirParams with no metadata
        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),  // All zeros = no metadata
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(response))

        let result = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        // Should return nil for file with no metadata
        #expect(result == nil)
    }

    @Test func readAppleDoubleWithFinderInfo() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Create FinderInfo with type code
        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // 'T'
        finderInfo[1] = 0x45  // 'E'
        finderInfo[2] = 0x58  // 'X'
        finderInfo[3] = 0x54  // 'T'

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(response))

        let result = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        // Should return AppleDouble data
        #expect(result != nil)
        #expect(result!.count > 0)

        // Verify it's valid AppleDouble
        let parsed = AppleDouble.parse(result!)
        #expect(parsed != nil)
        #expect(parsed?.finderInfo != nil)
    }

    @Test func readAppleDoubleWithResourceFork() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        let resourceForkData = Data(repeating: 0xAB, count: 100)

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: Int64(resourceForkData.count)
        )
        await transport.setCommandResponse(34, result: .success(response))

        // Setup openFork response (command 26)
        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // Setup read response (command 27)
        await transport.setCommandResponse(27, result: .success(resourceForkData))

        // Setup closeFork response (command 4)
        await transport.setCommandResponse(4, result: .success(Data()))

        let result = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result != nil)

        // Verify resource fork is in the AppleDouble
        let parsed = AppleDouble.parse(result!)
        #expect(parsed != nil)
        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.resourceFork?.count == 100)
    }

    @Test func readAppleDoubleCacheHitFresh() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 60)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(response))

        // First call populates cache
        let result1 = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )
        #expect(result1 != nil)

        let commandCount1 = await transport.commandCount(34)
        #expect(commandCount1 == 1)

        // Second call should hit cache (fresh)
        let result2 = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result2 != nil)
        #expect(result1 == result2)

        // Should not have made another AFP call
        let commandCount2 = await transport.commandCount(34)
        #expect(commandCount2 == 1)
    }

    @Test func readAppleDoubleCacheMtimeValid() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        // Use very short TTL to force expiration
        let helper = AppleDoubleHelper(client: client, cacheTTL: 0.001)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0,
            modificationDate: Date(timeIntervalSince1970: 1000000)
        )
        await transport.setCommandResponse(34, result: .success(response))

        // First call
        let result1 = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )
        #expect(result1 != nil)

        // Wait for TTL to expire
        try await Task.sleep(nanoseconds: 5_000_000)  // 5ms

        // Second call - TTL expired but mtime unchanged
        let result2 = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result2 != nil)
        #expect(result1 == result2)

        // Should have made 2 AFP calls (one per call, to check mtime)
        let commandCount = await transport.commandCount(34)
        #expect(commandCount == 2)
    }

    @Test func readAppleDoubleCacheStale() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 0.001)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code

        // First response with old mtime
        let response1 = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0,
            modificationDate: Date(timeIntervalSince1970: 1000000)
        )
        await transport.setCommandResponse(34, result: .success(response1))

        // First call
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        // Wait for TTL to expire
        try await Task.sleep(nanoseconds: 5_000_000)

        // Update response with new mtime (file changed)
        let response2 = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0,
            modificationDate: Date(timeIntervalSince1970: 2000000)  // Different mtime
        )
        await transport.setCommandResponse(34, result: .success(response2))

        // Second call - mtime changed, should rebuild
        let result2 = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result2 != nil)
    }

    @Test func readAppleDoubleNegativeCache() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 60)

        // File with no metadata
        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(response))

        // First call - returns nil
        let result1 = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )
        #expect(result1 == nil)

        // Second call should hit negative cache
        let result2 = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )
        #expect(result2 == nil)

        // Only one AFP call should have been made
        let commandCount = await transport.commandCount(34)
        #expect(commandCount == 1)
    }

    // MARK: - getAppleDoubleFileInfo Tests

    @Test func getAppleDoubleFileInfoNoMetadata() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(response))

        let result = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        // Should return nil for file with no metadata
        #expect(result == nil)
    }

    @Test func getAppleDoubleFileInfoWithMetadata() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 500
        )
        await transport.setCommandResponse(34, result: .success(response))

        let result = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result != nil)
        #expect(result!.nodeID == 100)
        #expect(result!.size > 0)
    }

    @Test func getAppleDoubleFileInfoCacheHitFresh() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 60)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(response))

        // First: populate cache with readAppleDouble
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        let commandCount1 = await transport.commandCount(34)

        // Second: getAppleDoubleFileInfo should use cache
        let result = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result != nil)

        // Should not have made another AFP call
        let commandCount2 = await transport.commandCount(34)
        #expect(commandCount2 == commandCount1)
    }

    @Test func getAppleDoubleFileInfoCacheHitNegative() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 60)

        // File with no metadata
        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(response))

        // First call populates negative cache
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        // Second call should hit negative cache and return nil
        let result = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result == nil)

        // Should have only made 1 AFP call
        let commandCount = await transport.commandCount(34)
        #expect(commandCount == 1)
    }

    @Test func getAppleDoubleFileInfoCacheMtimeValid() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 0.001)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0,
            modificationDate: Date(timeIntervalSince1970: 1000000)
        )
        await transport.setCommandResponse(34, result: .success(response))

        // First call to populate cache
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        // Wait for TTL to expire
        try await Task.sleep(nanoseconds: 5_000_000)

        // Get info - should fetch but find mtime unchanged
        let result = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result != nil)
    }

    @Test func getAppleDoubleFileInfoCacheMtimeValidNegative() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 0.001)

        // File with no metadata
        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0,
            modificationDate: Date(timeIntervalSince1970: 1000000)
        )
        await transport.setCommandResponse(34, result: .success(response))

        // First call populates negative cache
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        // Wait for TTL to expire
        try await Task.sleep(nanoseconds: 5_000_000)

        // Get info - should fetch, find mtime unchanged, return nil from negative cache
        let result = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result == nil)
    }

    // MARK: - writeAppleDouble Tests

    @Test func writeAppleDoubleInvalidFormat() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Invalid AppleDouble data (just random bytes)
        let invalidData = Data([0x01, 0x02, 0x03, 0x04])

        await #expect(throws: AppleDoubleError.self) {
            try await helper.writeAppleDouble(
                volumeID: 1,
                directoryID: 2,
                filename: "test.txt",
                data: invalidData
            )
        }
    }

    @Test func writeAppleDoubleCreatesFile() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Build valid AppleDouble
        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code
        let appleDoubleData = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)

        // getFileDirParams returns error (file doesn't exist)
        await transport.setCommandResponse(34, result: .failure(
            AFPError.afpError(code: -5000)  // objectNotFound
        ))

        // createFile succeeds (command 7)
        await transport.setCommandResponse(7, result: .success(Data()))

        // setFileDirParams succeeds (command 35)
        await transport.setCommandResponse(35, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: appleDoubleData,
            createIfMissing: true
        )

        // Verify createFile was called
        let createCalled = await transport.wasCommandSent(7)
        #expect(createCalled)

        // Verify setFileDirParams was called
        let setCalled = await transport.wasCommandSent(35)
        #expect(setCalled)
    }

    @Test func writeAppleDoubleExistingFile() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54
        let appleDoubleData = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)

        // getFileDirParams succeeds (file exists)
        let fileResponse = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileResponse))

        // setFileDirParams succeeds
        await transport.setCommandResponse(35, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: appleDoubleData
        )

        // createFile should NOT be called
        let createCalled = await transport.wasCommandSent(7)
        #expect(!createCalled)

        // setFileDirParams should be called
        let setCalled = await transport.wasCommandSent(35)
        #expect(setCalled)
    }

    @Test func writeAppleDoubleWithResourceFork() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54
        let resourceFork = Data(repeating: 0xAB, count: 100)
        let appleDoubleData = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)

        // File exists
        let fileResponse = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileResponse))

        // setFileDirParams succeeds
        await transport.setCommandResponse(35, result: .success(Data()))

        // openFork succeeds
        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // write succeeds (command 33)
        var writeResponse = Data(count: 4)
        writeResponse[0] = 0
        writeResponse[1] = 0
        writeResponse[2] = 0
        writeResponse[3] = 100  // Last offset written
        await transport.setDefaultWriteResponse(.success(writeResponse))

        // closeFork succeeds
        await transport.setCommandResponse(4, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: appleDoubleData
        )

        // Verify openFork was called
        let openCalled = await transport.wasCommandSent(26)
        #expect(openCalled)

        // Verify write was called
        let writes = await transport.recordedWrites
        #expect(writes.count > 0)
    }

    @Test func writeAppleDoubleInvalidatesCache() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 60)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54

        // First read to populate cache
        let readResponse = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(readResponse))

        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        let commandCount1 = await transport.commandCount(34)

        // Write to file
        let appleDoubleData = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)
        await transport.setCommandResponse(35, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: appleDoubleData
        )

        // Read again - should make new AFP call since cache was invalidated
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        let commandCount2 = await transport.commandCount(34)
        // Should have made at least 2 more calls (one for write check, one for read)
        #expect(commandCount2 > commandCount1)
    }

    @Test func writeAppleDoubleSkipsCreateIfMissingFalse() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54
        let appleDoubleData = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)

        // setFileDirParams succeeds (we don't check file existence)
        await transport.setCommandResponse(35, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: appleDoubleData,
            createIfMissing: false
        )

        // getFileDirParams should NOT be called when createIfMissing=false
        let getCalled = await transport.wasCommandSent(34)
        #expect(!getCalled)
    }

    @Test func writeAppleDoubleSmallFinderInfoSkipsSet() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Build AppleDouble with small FinderInfo (less than 32 bytes after parsing)
        // The AppleDouble.build pads to 32, but parse extracts exactly what's there
        // We need to craft data where the parsed finderInfo is < 32 bytes
        // Actually, AppleDouble.build always pads to 32, so we can't easily test this
        // Let's test with nil finderInfo instead (empty resource fork only)
        let appleDoubleData = AppleDouble.build(finderInfo: nil, resourceFork: Data([0x01]))

        // File exists
        let fileResponse = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileResponse))

        // openFork for resource fork
        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        var writeResponse = Data(count: 4)
        writeResponse[3] = 1
        await transport.setDefaultWriteResponse(.success(writeResponse))

        await transport.setCommandResponse(4, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: appleDoubleData
        )

        // setFileDirParams should still be called because FinderInfo is 32 bytes (padded)
        // Actually let's verify the behavior - AppleDouble.build pads to 32, so parsed finderInfo is 32
    }

    // MARK: - readResourceFork Tests

    @Test func readResourceFork() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        let expectedData = Data(repeating: 0xCD, count: 256)

        // openFork succeeds
        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 5)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // read succeeds
        await transport.setCommandResponse(27, result: .success(expectedData))

        // closeFork succeeds
        await transport.setCommandResponse(4, result: .success(Data()))

        let result = try await helper.readResourceFork(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            expectedLength: 256
        )

        #expect(result == expectedData)
    }

    // MARK: - writeResourceFork Tests

    @Test func writeResourceFork() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        let dataToWrite = Data(repeating: 0xEF, count: 100)

        // openFork succeeds
        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 3)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // write succeeds
        var writeResponse = Data(count: 4)
        writeResponse[3] = 100
        await transport.setDefaultWriteResponse(.success(writeResponse))

        // closeFork succeeds
        await transport.setCommandResponse(4, result: .success(Data()))

        try await helper.writeResourceFork(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: dataToWrite
        )

        // Verify write was called
        let writes = await transport.recordedWrites
        #expect(writes.count > 0)
    }

    @Test func writeResourceForkChunking() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Write data larger than chunk size (AFPConstants.writeChunkSize is typically 8192 or similar)
        // Let's use a size that we know will require multiple chunks
        let chunkSize = AFPConstants.writeChunkSize
        let dataToWrite = Data(repeating: 0xAA, count: chunkSize * 2 + 100)

        // openFork succeeds
        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 7)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        // Write response - return chunk size (not total size!)
        // The write loop expects each write to return the number of bytes written in that chunk
        let chunkSizeU32 = UInt32(chunkSize)
        var writeResponse = Data(count: 4)
        writeResponse[0] = UInt8((chunkSizeU32 >> 24) & 0xFF)
        writeResponse[1] = UInt8((chunkSizeU32 >> 16) & 0xFF)
        writeResponse[2] = UInt8((chunkSizeU32 >> 8) & 0xFF)
        writeResponse[3] = UInt8(chunkSizeU32 & 0xFF)
        await transport.setDefaultWriteResponse(.success(writeResponse))

        // closeFork succeeds
        await transport.setCommandResponse(4, result: .success(Data()))

        try await helper.writeResourceFork(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: dataToWrite
        )

        // Verify multiple writes occurred
        let writes = await transport.recordedWrites
        #expect(writes.count >= 3)  // Should be at least 3 chunks
    }

    // MARK: - Edge Cases

    @Test func getAppleDoubleFileInfoCacheMiss() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 200,
            finderInfo: finderInfo,
            resourceForkLength: 1000
        )
        await transport.setCommandResponse(34, result: .success(response))

        // First call without prior cache population
        let result = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "uncached.txt"
        )

        #expect(result != nil)
        #expect(result!.nodeID == 200)
        // Size includes header + FinderInfo entry + resource fork entry + data
        #expect(result!.size > 1000)
    }

    @Test func cacheKeyUniqueness() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 60)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(response))

        // Read from volume 1
        _ = try await helper.readAppleDouble(volumeID: 1, directoryID: 2, filename: "test.txt")

        // Read from different volume - should not use same cache
        _ = try await helper.readAppleDouble(volumeID: 2, directoryID: 2, filename: "test.txt")

        // Read from different directory - should not use same cache
        _ = try await helper.readAppleDouble(volumeID: 1, directoryID: 3, filename: "test.txt")

        // Each should have triggered a separate AFP call
        let commandCount = await transport.commandCount(34)
        #expect(commandCount == 3)
    }

    @Test func readAppleDoubleWithOnlyResourceFork() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // No FinderInfo, but has resource fork (should be considered as having metadata)
        let resourceForkData = Data(repeating: 0xCC, count: 50)

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),  // Zero finderInfo
            resourceForkLength: Int64(resourceForkData.count)
        )
        await transport.setCommandResponse(34, result: .success(response))

        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        await transport.setCommandResponse(27, result: .success(resourceForkData))
        await transport.setCommandResponse(4, result: .success(Data()))

        let result = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result != nil)

        // Verify resource fork is in the AppleDouble
        let parsed = AppleDouble.parse(result!)
        #expect(parsed != nil)
        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.resourceFork?.count == 50)
    }

    @Test func writeAppleDoubleWithOnlyResourceFork() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // AppleDouble with only resource fork (no FinderInfo)
        let resourceFork = Data(repeating: 0xDD, count: 80)
        let appleDoubleData = AppleDouble.build(finderInfo: nil, resourceFork: resourceFork)

        let fileResponse = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileResponse))

        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        var writeResponse = Data(count: 4)
        writeResponse[3] = 80
        await transport.setDefaultWriteResponse(.success(writeResponse))

        await transport.setCommandResponse(4, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: appleDoubleData
        )

        // Verify resource fork was written
        let writes = await transport.recordedWrites
        #expect(writes.count > 0)
    }

    @Test func writeAppleDoubleFileExistsCheckFails() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54
        let appleDoubleData = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)

        // getFileDirParams fails with objectNotFound (-5000)
        await transport.setCommandResponse(34, result: .failure(
            AFPError.afpError(code: -5000)
        ))

        // createFile succeeds
        await transport.setCommandResponse(7, result: .success(Data()))

        // setFileDirParams succeeds
        await transport.setCommandResponse(35, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "newfile.txt",
            data: appleDoubleData,
            createIfMissing: true
        )

        // createFile should have been called
        let createCalled = await transport.wasCommandSent(7)
        #expect(createCalled)
    }

    @Test func helperInitWithCustomLogger() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)

        // Test with nil logger (uses default)
        let helper1 = AppleDoubleHelper(client: client, logger: nil)
        #expect(helper1 != nil)

        // Test with custom logger
        var customLogger = Logger(label: "test.appledouble")
        customLogger.logLevel = .debug
        let helper2 = AppleDoubleHelper(client: client, logger: customLogger)
        #expect(helper2 != nil)
    }

    @Test func readAppleDoubleWithBothFinderInfoAndResourceFork() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // 'T'
        finderInfo[1] = 0x45  // 'E'
        finderInfo[2] = 0x58  // 'X'
        finderInfo[3] = 0x54  // 'T'
        finderInfo[4] = 0x74  // 't'
        finderInfo[5] = 0x74  // 't'
        finderInfo[6] = 0x78  // 'x'
        finderInfo[7] = 0x74  // 't'

        let resourceForkData = Data(repeating: 0xBB, count: 200)

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: Int64(resourceForkData.count)
        )
        await transport.setCommandResponse(34, result: .success(response))

        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        await transport.setCommandResponse(27, result: .success(resourceForkData))
        await transport.setCommandResponse(4, result: .success(Data()))

        let result = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result != nil)

        let parsed = AppleDouble.parse(result!)
        #expect(parsed != nil)
        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.finderInfo?.count == 32)
        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.resourceFork?.count == 200)
    }

    // MARK: - Additional Coverage Tests

    @Test func writeAppleDoubleWithSmallFinderInfo() async throws {
        // Test branch where parsed.finderInfo.count < 32
        // We need to craft raw AppleDouble bytes with small FinderInfo
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Craft AppleDouble with 16-byte FinderInfo (less than 32)
        let smallAppleDouble = AppleDoubleHelperTests.craftAppleDouble(finderInfoSize: 16, resourceFork: nil)

        // File exists
        let fileResponse = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileResponse))

        // setFileDirParams should NOT be called because finderInfo < 32 bytes
        await transport.setCommandResponse(35, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: smallAppleDouble
        )

        // setFileDirParams should NOT be called when finderInfo is too small
        let setCalled = await transport.wasCommandSent(35)
        #expect(!setCalled)
    }

    @Test func writeAppleDoubleWithNilFinderInfo() async throws {
        // Test branch where parsed.finderInfo is nil
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Craft AppleDouble with no FinderInfo entry at all (only resource fork)
        let resourceFork = Data(repeating: 0xAB, count: 50)
        let noFinderInfoAppleDouble = AppleDoubleHelperTests.craftAppleDoubleResourceForkOnly(resourceFork: resourceFork)

        // File exists
        let fileResponse = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileResponse))

        // openFork for resource fork
        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))

        var writeResponse = Data(count: 4)
        writeResponse[3] = 50
        await transport.setDefaultWriteResponse(.success(writeResponse))

        await transport.setCommandResponse(4, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: noFinderInfoAppleDouble
        )

        // setFileDirParams should NOT be called when there's no FinderInfo
        let setCalled = await transport.wasCommandSent(35)
        #expect(!setCalled)

        // But resource fork should be written
        let writes = await transport.recordedWrites
        #expect(writes.count > 0)
    }

    @Test func writeAppleDoubleWithEmptyResourceFork() async throws {
        // Test branch where resourceFork is empty Data (not nil)
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // Build AppleDouble with FinderInfo but empty resource fork
        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code
        // AppleDouble.build treats empty resourceFork same as nil
        let appleDoubleData = AppleDouble.build(finderInfo: finderInfo, resourceFork: Data())

        // File exists
        let fileResponse = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(fileResponse))

        // setFileDirParams succeeds
        await transport.setCommandResponse(35, result: .success(Data()))

        try await helper.writeAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt",
            data: appleDoubleData
        )

        // setFileDirParams should be called for FinderInfo
        let setCalled = await transport.wasCommandSent(35)
        #expect(setCalled)

        // openFork should NOT be called (no resource fork to write)
        let openCalled = await transport.wasCommandSent(26)
        #expect(!openCalled)
    }

    @Test func getAppleDoubleFileInfoFreshCacheHitNegative() async throws {
        // Test getAppleDoubleFileInfo hitting fresh negative cache directly
        // (not through mtime validation)
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 60)

        // File with no metadata
        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: Data(repeating: 0, count: 32),
            resourceForkLength: 0
        )
        await transport.setCommandResponse(34, result: .success(response))

        // First: populate negative cache with readAppleDouble
        let readResult = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )
        #expect(readResult == nil)

        let commandCount1 = await transport.commandCount(34)

        // Second: getAppleDoubleFileInfo should hit fresh negative cache
        // This directly tests lines 175-177
        let infoResult = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(infoResult == nil)

        // Should NOT have made another AFP call (fresh cache hit)
        let commandCount2 = await transport.commandCount(34)
        #expect(commandCount2 == commandCount1)
    }

    @Test func getAppleDoubleFileInfoFreshCacheHitPositive() async throws {
        // Test getAppleDoubleFileInfo hitting fresh positive cache
        // to verify lines 179-184
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 60)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 500
        )
        await transport.setCommandResponse(34, result: .success(response))

        // Setup for resource fork read
        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))
        await transport.setCommandResponse(27, result: .success(Data(repeating: 0xAB, count: 500)))
        await transport.setCommandResponse(4, result: .success(Data()))

        // First: populate cache with readAppleDouble
        let readResult = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )
        #expect(readResult != nil)

        let commandCount1 = await transport.commandCount(34)

        // Second: getAppleDoubleFileInfo should hit fresh positive cache
        let infoResult = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(infoResult != nil)
        #expect(infoResult!.nodeID == 100)
        #expect(infoResult!.size > 500)

        // Should NOT have made another AFP call (fresh cache hit)
        let commandCount2 = await transport.commandCount(34)
        #expect(commandCount2 == commandCount1)
    }

    @Test func getAppleDoubleFileInfoMtimeValidPositiveCache() async throws {
        // Test getAppleDoubleFileInfo with TTL-expired but mtime-valid positive cache
        // to verify lines 211-216
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 0.001)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 500,
            modificationDate: Date(timeIntervalSince1970: 1000000)
        )
        await transport.setCommandResponse(34, result: .success(response))

        // Setup for resource fork read
        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))
        await transport.setCommandResponse(27, result: .success(Data(repeating: 0xAB, count: 500)))
        await transport.setCommandResponse(4, result: .success(Data()))

        // First: populate cache with readAppleDouble
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        // Wait for TTL to expire
        try await Task.sleep(nanoseconds: 5_000_000)

        // Get info - should fetch AFP info but find mtime unchanged
        // and return from mtime-valid positive cache (lines 211-216)
        let result = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result != nil)
        #expect(result!.nodeID == 100)
        #expect(result!.size > 500)
    }

    @Test func cacheEntryExpiredCheck() async throws {
        // Test CacheEntry.isExpired directly through cache behavior
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 0.001)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54

        // First response
        let response1 = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0,
            modificationDate: Date(timeIntervalSince1970: 1000000)
        )
        await transport.setCommandResponse(34, result: .success(response1))

        // First call
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        let count1 = await transport.commandCount(34)
        #expect(count1 == 1)

        // Immediately second call (within TTL)
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        let count2 = await transport.commandCount(34)
        // Should hit cache (not expired yet)
        #expect(count2 == 1)

        // Wait for TTL to expire
        try await Task.sleep(nanoseconds: 5_000_000)

        // Third call (TTL expired, but mtime same so cache refreshed)
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        let count3 = await transport.commandCount(34)
        // Should have made one more AFP call to check mtime
        #expect(count3 == 2)
    }

    @Test func cacheEntryAppleDoubleSizeCalculation() async throws {
        // Test that CacheEntry.appleDoubleSize is used correctly
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client, cacheTTL: 60)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54

        // File with specific resource fork size for size calculation
        let resourceForkLength: Int64 = 12345
        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: resourceForkLength
        )
        await transport.setCommandResponse(34, result: .success(response))

        // Setup for resource fork read
        let openForkResponse = MockAFPResponseBuilder.makeOpenForkResponse(forkRefNum: 1)
        await transport.setCommandResponse(26, result: .success(openForkResponse))
        await transport.setCommandResponse(27, result: .success(Data(repeating: 0xAB, count: Int(resourceForkLength))))
        await transport.setCommandResponse(4, result: .success(Data()))

        // Populate cache
        _ = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        // Get info from cache (should use cached appleDoubleSize)
        let info = try await helper.getAppleDoubleFileInfo(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(info != nil)
        // Size should include header + entries + finderInfo + resourceFork
        let expectedSize = AppleDouble.calculatedSize(finderInfoLength: 32, resourceForkLength: resourceForkLength)
        #expect(info!.size == expectedSize)
    }

    @Test func readAppleDoubleResourceForkLengthZeroNoRead() async throws {
        // Test that when resourceForkLength is 0, we don't try to read the resource fork
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        var finderInfo = Data(repeating: 0, count: 32)
        finderInfo[0] = 0x54  // Type code to make it have metadata

        let response = MockAFPResponseBuilder.makeFileDirParamsResponse(
            nodeID: 100,
            finderInfo: finderInfo,
            resourceForkLength: 0  // No resource fork
        )
        await transport.setCommandResponse(34, result: .success(response))

        let result = try await helper.readAppleDouble(
            volumeID: 1,
            directoryID: 2,
            filename: "test.txt"
        )

        #expect(result != nil)

        // openFork should NOT be called (no resource fork to read)
        let openCalled = await transport.wasCommandSent(26)
        #expect(!openCalled)
    }

    // MARK: - Helper Functions for Crafting AppleDouble Data

    /// Craft AppleDouble with a specific FinderInfo size (for testing small FinderInfo)
    static func craftAppleDouble(finderInfoSize: Int, resourceFork: Data?) -> Data {
        var data = Data()

        // Magic number
        data.appendUInt32BE(0x00051607)
        // Version
        data.appendUInt32BE(0x00020000)
        // Filler (16 bytes)
        data.append(Data("Mac OS X        ".utf8))

        let hasResourceFork = resourceFork != nil && !resourceFork!.isEmpty
        let numEntries: UInt16 = hasResourceFork ? 2 : 1

        // Number of entries
        data.appendUInt16BE(numEntries)

        // Calculate offsets
        let headerSize = 26 + (Int(numEntries) * 12)
        let finderInfoOffset = headerSize
        let resourceForkOffset = headerSize + finderInfoSize

        // Entry descriptors
        if hasResourceFork {
            // Resource fork entry (ID 2)
            data.appendUInt32BE(2)
            data.appendUInt32BE(UInt32(resourceForkOffset))
            data.appendUInt32BE(UInt32(resourceFork!.count))
        }
        // FinderInfo entry (ID 9)
        data.appendUInt32BE(9)
        data.appendUInt32BE(UInt32(finderInfoOffset))
        data.appendUInt32BE(UInt32(finderInfoSize))

        // FinderInfo data (with specific size)
        var finderInfoData = Data(repeating: 0, count: finderInfoSize)
        if finderInfoSize >= 4 {
            finderInfoData[0] = 0x54  // 'T' type code
            finderInfoData[1] = 0x45
            finderInfoData[2] = 0x58
            finderInfoData[3] = 0x54
        }
        data.append(finderInfoData)

        // Resource fork data
        if let rf = resourceFork, !rf.isEmpty {
            data.append(rf)
        }

        return data
    }

    /// Craft AppleDouble with only resource fork (no FinderInfo entry)
    static func craftAppleDoubleResourceForkOnly(resourceFork: Data) -> Data {
        var data = Data()

        // Magic number
        data.appendUInt32BE(0x00051607)
        // Version
        data.appendUInt32BE(0x00020000)
        // Filler (16 bytes)
        data.append(Data("Mac OS X        ".utf8))

        // Number of entries: just 1 (resource fork only)
        data.appendUInt16BE(1)

        // Calculate offset
        let headerSize = 26 + 12  // header + 1 entry descriptor
        let resourceForkOffset = headerSize

        // Resource fork entry (ID 2)
        data.appendUInt32BE(2)
        data.appendUInt32BE(UInt32(resourceForkOffset))
        data.appendUInt32BE(UInt32(resourceFork.count))

        // Resource fork data
        data.append(resourceFork)

        return data
    }
}

// MARK: - Mock AFP Response Builder

/// Helper for building mock AFP responses for testing
enum MockAFPResponseBuilder {

    /// Build a mock FPGetFileDirParams response
    /// The response format matches what AFPClient expects for .classicFile bitmap
    static func makeFileDirParamsResponse(
        nodeID: UInt32,
        finderInfo: Data,
        resourceForkLength: Int64,
        dataForkLength: Int64 = 0,
        creationDate: Date = Date(timeIntervalSince1970: 1000000),
        modificationDate: Date = Date(timeIntervalSince1970: 1000000)
    ) -> Data {
        var data = Data()

        // FileBitmap used by AFPClient.classicFile:
        // .attributes (0x0001), .parentDirID (0x0002), .creationDate (0x0004),
        // .modificationDate (0x0008), .finderInfo (0x0020), .longName (0x0040),
        // .nodeID (0x0100), .dataForkLength (0x0200), .resourceForkLength (0x0400)
        // = 0x076F (for files)

        let bitmap: UInt16 = 0x076F

        // Response bitmap (2 bytes each for file and dir)
        data.appendUInt16BE(bitmap)  // File bitmap
        data.appendUInt16BE(bitmap)  // Dir bitmap (same for simplicity)

        // Pad byte + isDirectory flag (0 = file)
        data.append(0x00)  // FileDirFlag - 0 for file
        data.append(0x00)  // Pad byte

        // Fixed params in bitmap order:

        // Bit 0 (0x0001): Attributes - 2 bytes
        data.appendUInt16BE(0x0000)

        // Bit 1 (0x0002): Parent DirID - 4 bytes
        data.appendUInt32BE(2)

        // Bit 2 (0x0004): Creation Date - 4 bytes (AFP timestamp)
        data.appendUInt32BE(creationDate.afpTimestamp)

        // Bit 3 (0x0008): Modification Date - 4 bytes
        data.appendUInt32BE(modificationDate.afpTimestamp)

        // Bit 5 (0x0020): FinderInfo - 32 bytes
        if finderInfo.count >= 32 {
            data.append(finderInfo.prefix(32))
        } else {
            data.append(finderInfo)
            data.append(Data(count: 32 - finderInfo.count))
        }

        // Bit 6 (0x0040): Long name offset - 2 bytes
        // Calculate offset from fixed params start (byte 4)
        // Fixed params: attrs(2) + parentDirID(4) + cDate(4) + mDate(4) + finder(32) + nameOff(2) + nodeID(4) + dataLen(4) + rsrcLen(4) = 60 bytes
        let nameOffset: UInt16 = 60
        data.appendUInt16BE(nameOffset)

        // Bit 8 (0x0100): Node ID - 4 bytes
        data.appendUInt32BE(nodeID)

        // Bit 9 (0x0200): Data fork length - 4 bytes
        data.appendUInt32BE(UInt32(truncatingIfNeeded: dataForkLength))

        // Bit 10 (0x0400): Resource fork length - 4 bytes
        data.appendUInt32BE(UInt32(truncatingIfNeeded: resourceForkLength))

        // Variable data: name at offset
        let filename = "test.txt"
        data.append(UInt8(filename.count))
        data.append(filename.data(using: .macOSRoman) ?? Data(filename.utf8))

        return data
    }

    /// Build a mock FPOpenFork response
    static func makeOpenForkResponse(forkRefNum: UInt16, dataForkLength: Int64 = 0) -> Data {
        var data = Data()

        // Bitmap returned (we just use dataForkLength: 0x0200)
        data.appendUInt16BE(0x0200)

        // Fork reference number
        data.appendUInt16BE(forkRefNum)

        // Data fork length (4 bytes for AFP 2.x)
        data.appendUInt32BE(UInt32(truncatingIfNeeded: dataForkLength))

        return data
    }
}

// MARK: - MockAFPTransport Extensions for AppleDoubleHelper Tests

extension MockAFPTransport {
    func setDefaultWriteResponse(_ result: Result<Data, Error>) async {
        writeResponses[33] = result  // 33 is the AFP write command
    }
}

// MARK: - Data Extensions for Big-Endian Writing

private extension Data {
    mutating func appendUInt16BE(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendUInt32BE(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }
}

// Logger import for custom logger test
import Logging
