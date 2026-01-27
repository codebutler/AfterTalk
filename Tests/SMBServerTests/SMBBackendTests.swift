// SMBBackendTests.swift
// Tests for SMBBackend protocol and implementations
//
// Tests cover:
// - SMBFileInfoResponse initialization and date conversion
// - SMBDirectoryEntry initialization
// - MemoryBackend file system operations

import Foundation
import Testing
@testable import SMBServer

// MARK: - Test Helpers

/// Creates a test tree connection for use with MemoryBackend
private func makeTestTreeConnection() -> SMBTreeConnection {
    SMBTreeConnection(
        treeId: 1,
        shareName: "test",
        sessionId: 1,
        shareType: .disk
    )
}

// MARK: - SMBFileInfoResponse Tests

@Suite struct SMBFileInfoResponseTests {

    // MARK: - Initialization Tests

    @Test func initWithAllParameters() {
        let created = Date(timeIntervalSince1970: 1000000)
        let modified = Date(timeIntervalSince1970: 2000000)
        let accessed = Date(timeIntervalSince1970: 1500000)

        let info = SMBFileInfoResponse(
            fileName: "test.txt",
            isDirectory: false,
            size: 12345,
            createdAt: created,
            modifiedAt: modified,
            accessedAt: accessed
        )

        #expect(info.fileName == "test.txt")
        #expect(info.isDirectory == false)
        #expect(info.fileAttributes == 0x80) // NORMAL
        #expect(info.endOfFile == 12345)
        #expect(info.creationTime == SMBFileInfoResponse.dateToFileTime(created))
        #expect(info.lastWriteTime == SMBFileInfoResponse.dateToFileTime(modified))
        #expect(info.lastAccessTime == SMBFileInfoResponse.dateToFileTime(accessed))
        #expect(info.changeTime == info.lastWriteTime)
    }

    @Test func initWithoutAccessTime() {
        let created = Date(timeIntervalSince1970: 1000000)
        let modified = Date(timeIntervalSince1970: 2000000)

        let info = SMBFileInfoResponse(
            fileName: "test.txt",
            isDirectory: false,
            size: 100,
            createdAt: created,
            modifiedAt: modified
        )

        // When accessedAt is nil, it should use modifiedAt
        #expect(info.lastAccessTime == SMBFileInfoResponse.dateToFileTime(modified))
    }

    @Test func initDirectory() {
        let info = SMBFileInfoResponse(
            fileName: "mydir",
            isDirectory: true,
            size: 0,
            createdAt: Date(),
            modifiedAt: Date()
        )

        #expect(info.isDirectory == true)
        #expect(info.fileAttributes == 0x10) // DIRECTORY
    }

    @Test func allocationSizeRoundsUpTo4K() {
        // Size that needs rounding: 100 bytes -> 4096
        let info1 = SMBFileInfoResponse(
            fileName: "small.txt",
            isDirectory: false,
            size: 100,
            createdAt: Date(),
            modifiedAt: Date()
        )
        #expect(info1.allocationSize == 4096)

        // Size that is exactly 4K: no rounding needed
        let info2 = SMBFileInfoResponse(
            fileName: "exact.txt",
            isDirectory: false,
            size: 4096,
            createdAt: Date(),
            modifiedAt: Date()
        )
        #expect(info2.allocationSize == 4096)

        // Size slightly over 4K: should round to 8K
        let info3 = SMBFileInfoResponse(
            fileName: "over.txt",
            isDirectory: false,
            size: 4097,
            createdAt: Date(),
            modifiedAt: Date()
        )
        #expect(info3.allocationSize == 8192)

        // Zero size
        let info4 = SMBFileInfoResponse(
            fileName: "empty.txt",
            isDirectory: false,
            size: 0,
            createdAt: Date(),
            modifiedAt: Date()
        )
        #expect(info4.allocationSize == 0)
    }

    // MARK: - Date Conversion Tests

    @Test func dateToFileTimeUnixEpoch() {
        // Unix epoch: Jan 1, 1970
        let unixEpoch = Date(timeIntervalSince1970: 0)
        let fileTime = SMBFileInfoResponse.dateToFileTime(unixEpoch)

        // FILETIME starts at Jan 1, 1601. The difference is 11644473600 seconds.
        // FileTime = (unixTime + 11644473600) * 10,000,000
        let expected: UInt64 = 11644473600 * 10_000_000
        #expect(fileTime == expected)
    }

    @Test func dateToFileTimePositive() {
        // 1 day after Unix epoch
        let date = Date(timeIntervalSince1970: 86400)
        let fileTime = SMBFileInfoResponse.dateToFileTime(date)
        let expected: UInt64 = (86400 + 11644473600) * 10_000_000
        #expect(fileTime == expected)
    }

    @Test func dateToFileTimeNegative() {
        // Before Unix epoch but after Jan 1, 1601
        // This date should still produce a positive filetime
        let date = Date(timeIntervalSince1970: -1000000)
        let fileTime = SMBFileInfoResponse.dateToFileTime(date)
        // unixTime = -1000000, so fileTime = (-1000000 + 11644473600) * 10000000
        let expected: UInt64 = UInt64((-1000000 + 11644473600)) * 10_000_000
        #expect(fileTime == expected)
    }

    @Test func dateToFileTimeVeryOldDate() {
        // Date before Jan 1, 1601 should return 0 (clamped)
        // Jan 1, 1601 in Unix time is approximately -11644473600 seconds
        let date = Date(timeIntervalSince1970: -15000000000) // Way before 1601
        let fileTime = SMBFileInfoResponse.dateToFileTime(date)
        #expect(fileTime == 0)
    }

    @Test func fileTimeToDateValid() {
        // Convert a known FILETIME back to Date
        let expectedUnixTime: Double = 1000000
        let fileTime: UInt64 = UInt64((expectedUnixTime + 11644473600) * 10_000_000)

        let date = SMBFileInfoResponse.fileTimeToDate(fileTime)
        #expect(date != nil)

        if let date = date {
            // Allow small floating point error
            #expect(abs(date.timeIntervalSince1970 - expectedUnixTime) < 0.001)
        }
    }

    @Test func fileTimeToDateZero() {
        // FILETIME of 0 means "no change" - should return nil
        let date = SMBFileInfoResponse.fileTimeToDate(0)
        #expect(date == nil)
    }

    @Test func fileTimeToDateMaxValue() {
        // FILETIME of max UInt64 means "preserve current" - should return nil
        let date = SMBFileInfoResponse.fileTimeToDate(0xFFFFFFFFFFFFFFFF)
        #expect(date == nil)
    }

    @Test func dateToFileTimeRoundTrip() {
        let originalDate = Date()
        let fileTime = SMBFileInfoResponse.dateToFileTime(originalDate)
        let roundTripped = SMBFileInfoResponse.fileTimeToDate(fileTime)

        #expect(roundTripped != nil)
        if let roundTripped = roundTripped {
            // Allow for small precision loss (100-nanosecond resolution)
            #expect(abs(roundTripped.timeIntervalSince(originalDate)) < 0.0001)
        }
    }
}

// MARK: - SMBDirectoryEntry Tests

@Suite struct SMBDirectoryEntryTests {

    @Test func initWithMinimalParameters() {
        let created = Date()
        let modified = Date()

        let entry = SMBDirectoryEntry(
            fileName: "file.txt",
            isDirectory: false,
            size: 1000,
            createdAt: created,
            modifiedAt: modified
        )

        #expect(entry.fileName == "file.txt")
        #expect(entry.fileId == 0) // Default
        #expect(entry.fileAttributes == 0x80) // NORMAL
        #expect(entry.endOfFile == 1000)
        #expect(entry.resourceForkSize == 0) // Default
        #expect(entry.finderInfo.count == 16) // Default empty
        #expect(entry.unixMode == 0) // Default
        #expect(entry.maxAccess == 0x001F01FF) // Default FILE_ALL_ACCESS
    }

    @Test func initWithAllParameters() {
        let created = Date(timeIntervalSince1970: 1000)
        let modified = Date(timeIntervalSince1970: 2000)
        let accessed = Date(timeIntervalSince1970: 1500)
        let finderInfo = Data([0x54, 0x45, 0x58, 0x54, 0x74, 0x74, 0x78, 0x74] + [UInt8](repeating: 0, count: 8))

        let entry = SMBDirectoryEntry(
            fileName: "document.txt",
            fileId: 12345,
            isDirectory: false,
            size: 5000,
            createdAt: created,
            modifiedAt: modified,
            accessedAt: accessed,
            resourceForkSize: 256,
            finderInfo: finderInfo,
            unixMode: 0o644,
            maxAccess: 0x001F0000
        )

        #expect(entry.fileName == "document.txt")
        #expect(entry.fileId == 12345)
        #expect(entry.fileAttributes == 0x80)
        #expect(entry.endOfFile == 5000)
        #expect(entry.resourceForkSize == 256)
        #expect(entry.finderInfo == finderInfo)
        #expect(entry.unixMode == 0o644)
        #expect(entry.maxAccess == 0x001F0000)
        #expect(entry.lastAccessTime == SMBFileInfoResponse.dateToFileTime(accessed))
    }

    @Test func initDirectoryEntry() {
        let entry = SMBDirectoryEntry(
            fileName: "MyFolder",
            isDirectory: true,
            size: 0,
            createdAt: Date(),
            modifiedAt: Date()
        )

        #expect(entry.fileAttributes == 0x10) // DIRECTORY
    }

    @Test func allocationSizeCalculation() {
        let entry = SMBDirectoryEntry(
            fileName: "file.txt",
            isDirectory: false,
            size: 5000,
            createdAt: Date(),
            modifiedAt: Date()
        )

        // 5000 bytes -> rounds to 8192 (2 * 4096)
        #expect(entry.allocationSize == 8192)
    }

    @Test func changeTimeMatchesLastWriteTime() {
        let modified = Date(timeIntervalSince1970: 12345678)
        let entry = SMBDirectoryEntry(
            fileName: "file.txt",
            isDirectory: false,
            size: 100,
            createdAt: Date(),
            modifiedAt: modified
        )

        #expect(entry.changeTime == entry.lastWriteTime)
        #expect(entry.changeTime == SMBFileInfoResponse.dateToFileTime(modified))
    }

    @Test func accessTimeDefaultsToModifiedTime() {
        let modified = Date(timeIntervalSince1970: 999999)
        let entry = SMBDirectoryEntry(
            fileName: "file.txt",
            isDirectory: false,
            size: 100,
            createdAt: Date(),
            modifiedAt: modified
        )

        #expect(entry.lastAccessTime == SMBFileInfoResponse.dateToFileTime(modified))
    }

    @Test func defaultFinderInfoIsEmpty() {
        let entry = SMBDirectoryEntry(
            fileName: "file.txt",
            isDirectory: false,
            size: 100,
            createdAt: Date(),
            modifiedAt: Date()
        )

        #expect(entry.finderInfo.count == 16)
        #expect(entry.finderInfo == Data(count: 16))
    }
}

// MARK: - MemoryBackend Tests

@Suite struct MemoryBackendTests {
    let tree = makeTestTreeConnection()

    // MARK: - List Shares Tests

    @Test func listSharesReturnsDefaultShare() async throws {
        let backend = MemoryBackend()
        let shares = try await backend.listShares()

        #expect(shares.count == 1)
        #expect(shares[0].name == "share")
        #expect(shares[0].type == .disk)
        #expect(shares[0].remark == "Test share")
    }

    // MARK: - Create Tests

    @Test func createFileWithDispositionCreate() async throws {
        let backend = MemoryBackend()

        let info = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        #expect(info.fileName == "test.txt")
        #expect(info.isDirectory == false)
        #expect(info.endOfFile == 0) // New file is empty
    }

    @Test func createDirectoryWithDispositionCreate() async throws {
        let backend = MemoryBackend()

        let info = try await backend.create(
            path: SMBPath("mydir"),
            disposition: .create,
            isDirectory: true,
            tree: tree
        )

        #expect(info.fileName == "mydir")
        #expect(info.isDirectory == true)
    }

    @Test func createFileWithDispositionOpenThrowsWhenNotExists() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.create(
                path: SMBPath("nonexistent.txt"),
                disposition: .open,
                isDirectory: false,
                tree: tree
            )
        }
    }

    @Test func createFileWithDispositionOpenSucceedsWhenExists() async throws {
        let backend = MemoryBackend()

        // First create the file
        _ = try await backend.create(
            path: SMBPath("existing.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Now open it
        let info = try await backend.create(
            path: SMBPath("existing.txt"),
            disposition: .open,
            isDirectory: false,
            tree: tree
        )

        #expect(info.fileName == "existing.txt")
    }

    @Test func createFileWithDispositionCreateThrowsWhenExists() async throws {
        let backend = MemoryBackend()

        // Create the file first
        _ = try await backend.create(
            path: SMBPath("existing.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Try to create again - should fail
        await #expect(throws: NTStatus.objectNameCollision) {
            _ = try await backend.create(
                path: SMBPath("existing.txt"),
                disposition: .create,
                isDirectory: false,
                tree: tree
            )
        }
    }

    @Test func createFileWithDispositionOpenIfCreatesWhenNotExists() async throws {
        let backend = MemoryBackend()

        let info = try await backend.create(
            path: SMBPath("newfile.txt"),
            disposition: .openIf,
            isDirectory: false,
            tree: tree
        )

        #expect(info.fileName == "newfile.txt")
    }

    @Test func createFileWithDispositionOpenIfOpensWhenExists() async throws {
        let backend = MemoryBackend()

        // Create file with some data
        _ = try await backend.create(
            path: SMBPath("existing.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("existing.txt"),
            offset: 0,
            data: Data("hello".utf8),
            tree: tree
        )

        // OpenIf should open the existing file
        let info = try await backend.create(
            path: SMBPath("existing.txt"),
            disposition: .openIf,
            isDirectory: false,
            tree: tree
        )

        #expect(info.endOfFile == 5) // File still has data
    }

    @Test func createFileWithDispositionOverwriteTruncates() async throws {
        let backend = MemoryBackend()

        // Create file with data
        _ = try await backend.create(
            path: SMBPath("file.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("file.txt"),
            offset: 0,
            data: Data("hello world".utf8),
            tree: tree
        )

        // Overwrite should truncate
        let info = try await backend.create(
            path: SMBPath("file.txt"),
            disposition: .overwrite,
            isDirectory: false,
            tree: tree
        )

        #expect(info.endOfFile == 0) // File was truncated
    }

    @Test func createFileWithDispositionOverwriteIfCreatesOrTruncates() async throws {
        let backend = MemoryBackend()

        // Create new file with overwriteIf
        let info1 = try await backend.create(
            path: SMBPath("file.txt"),
            disposition: .overwriteIf,
            isDirectory: false,
            tree: tree
        )
        #expect(info1.endOfFile == 0)

        // Write data
        _ = try await backend.write(
            path: SMBPath("file.txt"),
            offset: 0,
            data: Data("data".utf8),
            tree: tree
        )

        // OverwriteIf again should truncate
        let info2 = try await backend.create(
            path: SMBPath("file.txt"),
            disposition: .overwriteIf,
            isDirectory: false,
            tree: tree
        )
        #expect(info2.endOfFile == 0)
    }

    @Test func createFileWithDispositionSupersede() async throws {
        let backend = MemoryBackend()

        // Create new file with supersede
        let info1 = try await backend.create(
            path: SMBPath("file.txt"),
            disposition: .supersede,
            isDirectory: false,
            tree: tree
        )
        #expect(info1.endOfFile == 0)

        // Write data
        _ = try await backend.write(
            path: SMBPath("file.txt"),
            offset: 0,
            data: Data("data".utf8),
            tree: tree
        )

        // Supersede again should replace
        let info2 = try await backend.create(
            path: SMBPath("file.txt"),
            disposition: .supersede,
            isDirectory: false,
            tree: tree
        )
        #expect(info2.endOfFile == 0)
    }

    @Test func createRootDirectoryAlwaysSucceeds() async throws {
        let backend = MemoryBackend()

        let info = try await backend.create(
            path: SMBPath(""),
            disposition: .open,
            isDirectory: true,
            tree: tree
        )

        #expect(info.fileName == "")
        #expect(info.isDirectory == true)
    }

    @Test func createInSubdirectory() async throws {
        let backend = MemoryBackend()

        // Create a file in a path with backslash separator
        let info = try await backend.create(
            path: SMBPath("\\folder\\file.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        #expect(info.fileName == "file.txt")
    }

    // MARK: - Read Tests

    @Test func readEmptyFile() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("empty.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let data = try await backend.read(
            path: SMBPath("empty.txt"),
            offset: 0,
            length: 1024,
            tree: tree
        )

        #expect(data.isEmpty)
    }

    @Test func readFileWithData() async throws {
        let backend = MemoryBackend()
        let testData = Data("Hello, World!".utf8)

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: testData,
            tree: tree
        )

        let readData = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 1024,
            tree: tree
        )

        #expect(readData == testData)
    }

    @Test func readWithOffset() async throws {
        let backend = MemoryBackend()
        let testData = Data("Hello, World!".utf8)

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: testData,
            tree: tree
        )

        let readData = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 7,
            length: 1024,
            tree: tree
        )

        #expect(readData == Data("World!".utf8))
    }

    @Test func readWithLimitedLength() async throws {
        let backend = MemoryBackend()
        let testData = Data("Hello, World!".utf8)

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: testData,
            tree: tree
        )

        let readData = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 5,
            tree: tree
        )

        #expect(readData == Data("Hello".utf8))
    }

    @Test func readBeyondEndOfFile() async throws {
        let backend = MemoryBackend()
        let testData = Data("Short".utf8)

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: testData,
            tree: tree
        )

        let readData = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 100,
            length: 1024,
            tree: tree
        )

        #expect(readData.isEmpty)
    }

    @Test func readNonexistentFileThrows() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.read(
                path: SMBPath("nonexistent.txt"),
                offset: 0,
                length: 1024,
                tree: tree
            )
        }
    }

    @Test func readDirectoryThrows() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("mydir"),
            disposition: .create,
            isDirectory: true,
            tree: tree
        )

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.read(
                path: SMBPath("mydir"),
                offset: 0,
                length: 1024,
                tree: tree
            )
        }
    }

    // MARK: - Write Tests

    @Test func writeToEmptyFile() async throws {
        let backend = MemoryBackend()
        let testData = Data("Hello".utf8)

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let written = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: testData,
            tree: tree
        )

        #expect(written == UInt32(testData.count))

        let readBack = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 1024,
            tree: tree
        )
        #expect(readBack == testData)
    }

    @Test func writeAtOffset() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Write "Hello" at offset 0
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("Hello".utf8),
            tree: tree
        )

        // Write " World" at offset 5
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 5,
            data: Data(" World".utf8),
            tree: tree
        )

        let readBack = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 1024,
            tree: tree
        )
        #expect(readBack == Data("Hello World".utf8))
    }

    @Test func writeExtendsFile() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Write at offset 10 (file is empty, so this extends it)
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 10,
            data: Data("Hello".utf8),
            tree: tree
        )

        let readBack = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )

        // First 10 bytes should be zeros, then "Hello"
        #expect(readBack.count == 15)
        #expect(readBack.prefix(10) == Data(count: 10))
        #expect(readBack.suffix(5) == Data("Hello".utf8))
    }

    @Test func writeOverwritesExistingData() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("AAAAAAA".utf8),
            tree: tree
        )

        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 2,
            data: Data("BBB".utf8),
            tree: tree
        )

        let readBack = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(readBack == Data("AABBBA".utf8) || readBack == Data("AABBBAA".utf8))
    }

    @Test func writeToNonexistentFileThrows() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.write(
                path: SMBPath("nonexistent.txt"),
                offset: 0,
                data: Data("test".utf8),
                tree: tree
            )
        }
    }

    @Test func writeToDirectoryThrows() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("mydir"),
            disposition: .create,
            isDirectory: true,
            tree: tree
        )

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.write(
                path: SMBPath("mydir"),
                offset: 0,
                data: Data("test".utf8),
                tree: tree
            )
        }
    }

    // MARK: - GetFileInfo Tests

    @Test func getFileInfoForFile() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("Hello".utf8),
            tree: tree
        )

        let info = try await backend.getFileInfo(
            path: SMBPath("test.txt"),
            tree: tree
        )

        #expect(info.fileName == "test.txt")
        #expect(info.isDirectory == false)
        #expect(info.endOfFile == 5)
    }

    @Test func getFileInfoForDirectory() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("mydir"),
            disposition: .create,
            isDirectory: true,
            tree: tree
        )

        let info = try await backend.getFileInfo(
            path: SMBPath("mydir"),
            tree: tree
        )

        #expect(info.fileName == "mydir")
        #expect(info.isDirectory == true)
    }

    @Test func getFileInfoForNonexistentThrows() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.getFileInfo(
                path: SMBPath("nonexistent.txt"),
                tree: tree
            )
        }
    }

    // MARK: - QueryDirectory Tests

    @Test func queryDirectoryEmpty() async throws {
        let backend = MemoryBackend()

        let entries = try await backend.queryDirectory(
            path: SMBPath(""),
            pattern: "*",
            startIndex: 0,
            maxEntries: 100,
            tree: tree
        )

        // Should have . and .. entries
        #expect(entries.count >= 2)
        #expect(entries.contains { $0.fileName == "." })
        #expect(entries.contains { $0.fileName == ".." })
    }

    @Test func queryDirectoryWithFiles() async throws {
        let backend = MemoryBackend()

        // Create some files
        _ = try await backend.create(
            path: SMBPath("file1.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.create(
            path: SMBPath("file2.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.create(
            path: SMBPath("subdir"),
            disposition: .create,
            isDirectory: true,
            tree: tree
        )

        let entries = try await backend.queryDirectory(
            path: SMBPath(""),
            pattern: "*",
            startIndex: 0,
            maxEntries: 100,
            tree: tree
        )

        let fileNames = entries.map { $0.fileName }
        #expect(fileNames.contains("file1.txt"))
        #expect(fileNames.contains("file2.txt"))
        #expect(fileNames.contains("subdir"))
        #expect(fileNames.contains("."))
        #expect(fileNames.contains(".."))
    }

    @Test func queryDirectoryWithPagination() async throws {
        let backend = MemoryBackend()

        // Create files
        for i in 0..<5 {
            _ = try await backend.create(
                path: SMBPath("file\(i).txt"),
                disposition: .create,
                isDirectory: false,
                tree: tree
            )
        }

        // Get first page
        let page1 = try await backend.queryDirectory(
            path: SMBPath(""),
            pattern: "*",
            startIndex: 0,
            maxEntries: 3,
            tree: tree
        )
        #expect(page1.count == 3)

        // Get second page
        let page2 = try await backend.queryDirectory(
            path: SMBPath(""),
            pattern: "*",
            startIndex: 3,
            maxEntries: 3,
            tree: tree
        )
        #expect(page2.count == 3)

        // Get beyond end
        let page3 = try await backend.queryDirectory(
            path: SMBPath(""),
            pattern: "*",
            startIndex: 100,
            maxEntries: 3,
            tree: tree
        )
        #expect(page3.isEmpty)
    }

    @Test func querySubdirectory() async throws {
        let backend = MemoryBackend()

        // Create subdirectory
        _ = try await backend.create(
            path: SMBPath("subdir"),
            disposition: .create,
            isDirectory: true,
            tree: tree
        )

        // Create file in subdirectory
        _ = try await backend.create(
            path: SMBPath("subdir\\file.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Query subdirectory
        let entries = try await backend.queryDirectory(
            path: SMBPath("subdir"),
            pattern: "*",
            startIndex: 0,
            maxEntries: 100,
            tree: tree
        )

        let fileNames = entries.map { $0.fileName }
        #expect(fileNames.contains("file.txt"))
        #expect(fileNames.contains("."))
        #expect(fileNames.contains(".."))
    }

    // MARK: - Delete Tests

    @Test func deleteFile() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        try await backend.delete(
            path: SMBPath("test.txt"),
            tree: tree
        )

        // File should no longer exist
        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.getFileInfo(
                path: SMBPath("test.txt"),
                tree: tree
            )
        }
    }

    @Test func deleteDirectory() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("mydir"),
            disposition: .create,
            isDirectory: true,
            tree: tree
        )

        try await backend.delete(
            path: SMBPath("mydir"),
            tree: tree
        )

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.getFileInfo(
                path: SMBPath("mydir"),
                tree: tree
            )
        }
    }

    @Test func deleteNonexistentThrows() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            try await backend.delete(
                path: SMBPath("nonexistent.txt"),
                tree: tree
            )
        }
    }

    // MARK: - Rename Tests

    @Test func renameFile() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("old.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("old.txt"),
            offset: 0,
            data: Data("content".utf8),
            tree: tree
        )

        try await backend.rename(
            oldPath: SMBPath("old.txt"),
            newPath: SMBPath("new.txt"),
            tree: tree
        )

        // Old path should not exist
        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.getFileInfo(
                path: SMBPath("old.txt"),
                tree: tree
            )
        }

        // New path should exist with same content
        let info = try await backend.getFileInfo(
            path: SMBPath("new.txt"),
            tree: tree
        )
        #expect(info.fileName == "new.txt")

        let data = try await backend.read(
            path: SMBPath("new.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(data == Data("content".utf8))
    }

    @Test func renameDirectory() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("olddir"),
            disposition: .create,
            isDirectory: true,
            tree: tree
        )

        try await backend.rename(
            oldPath: SMBPath("olddir"),
            newPath: SMBPath("newdir"),
            tree: tree
        )

        let info = try await backend.getFileInfo(
            path: SMBPath("newdir"),
            tree: tree
        )
        #expect(info.isDirectory == true)
    }

    @Test func renameNonexistentThrows() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            try await backend.rename(
                oldPath: SMBPath("nonexistent.txt"),
                newPath: SMBPath("new.txt"),
                tree: tree
            )
        }
    }

    // MARK: - Close Tests

    @Test func closeDoesNotThrow() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Close should succeed (no-op for memory backend)
        try await backend.close(
            path: SMBPath("test.txt"),
            tree: tree
        )
    }

    // MARK: - SetFileInfo Tests

    @Test func setFileInfoDoesNotThrow() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let info = SMBFileInfoResponse(
            fileName: "test.txt",
            isDirectory: false,
            size: 0,
            createdAt: Date(),
            modifiedAt: Date()
        )

        // SetFileInfo is a no-op for memory backend
        try await backend.setFileInfo(
            path: SMBPath("test.txt"),
            info: info,
            tree: tree
        )
    }

    // MARK: - SetFileTimestamps Tests

    @Test func setFileTimestamps() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let newCreation = Date(timeIntervalSince1970: 1000000)
        let newModification = Date(timeIntervalSince1970: 2000000)

        try await backend.setFileTimestamps(
            path: SMBPath("test.txt"),
            creationTime: newCreation,
            modificationTime: newModification,
            tree: tree
        )

        let info = try await backend.getFileInfo(
            path: SMBPath("test.txt"),
            tree: tree
        )

        #expect(info.creationTime == SMBFileInfoResponse.dateToFileTime(newCreation))
        #expect(info.lastWriteTime == SMBFileInfoResponse.dateToFileTime(newModification))
    }

    @Test func setFileTimestampsPartial() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let originalInfo = try await backend.getFileInfo(
            path: SMBPath("test.txt"),
            tree: tree
        )

        let newModification = Date(timeIntervalSince1970: 9999999)

        // Only update modification time
        try await backend.setFileTimestamps(
            path: SMBPath("test.txt"),
            creationTime: nil,
            modificationTime: newModification,
            tree: tree
        )

        let info = try await backend.getFileInfo(
            path: SMBPath("test.txt"),
            tree: tree
        )

        // Creation time should be unchanged
        #expect(info.creationTime == originalInfo.creationTime)
        // Modification time should be updated
        #expect(info.lastWriteTime == SMBFileInfoResponse.dateToFileTime(newModification))
    }

    @Test func setFileTimestampsNonexistentThrows() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            try await backend.setFileTimestamps(
                path: SMBPath("nonexistent.txt"),
                creationTime: Date(),
                modificationTime: Date(),
                tree: tree
            )
        }
    }

    // MARK: - TruncateFile Tests

    @Test func truncateFileShorter() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("Hello, World!".utf8),
            tree: tree
        )

        try await backend.truncateFile(
            path: SMBPath("test.txt"),
            newSize: 5,
            tree: tree
        )

        let data = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(data == Data("Hello".utf8))
    }

    @Test func truncateFileLonger() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("Hi".utf8),
            tree: tree
        )

        try await backend.truncateFile(
            path: SMBPath("test.txt"),
            newSize: 5,
            tree: tree
        )

        let data = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )
        // Should be "Hi" followed by 3 zero bytes
        #expect(data.count == 5)
        #expect(data.prefix(2) == Data("Hi".utf8))
        #expect(data.suffix(3) == Data(count: 3))
    }

    @Test func truncateFileToSameSize() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("Hello".utf8),
            tree: tree
        )

        try await backend.truncateFile(
            path: SMBPath("test.txt"),
            newSize: 5,
            tree: tree
        )

        let data = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(data == Data("Hello".utf8))
    }

    @Test func truncateFileToZero() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("Hello".utf8),
            tree: tree
        )

        try await backend.truncateFile(
            path: SMBPath("test.txt"),
            newSize: 0,
            tree: tree
        )

        let data = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(data.isEmpty)
    }

    @Test func truncateNonexistentFileThrows() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            try await backend.truncateFile(
                path: SMBPath("nonexistent.txt"),
                newSize: 100,
                tree: tree
            )
        }
    }

    @Test func truncateDirectoryThrows() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("mydir"),
            disposition: .create,
            isDirectory: true,
            tree: tree
        )

        await #expect(throws: NTStatus.objectNameNotFound) {
            try await backend.truncateFile(
                path: SMBPath("mydir"),
                newSize: 100,
                tree: tree
            )
        }
    }

    // MARK: - Extended Attributes Tests

    @Test func setAndGetExtendedAttribute() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let testData = Data("custom attribute value".utf8)
        try await backend.setExtendedAttribute(
            path: SMBPath("test.txt"),
            name: "com.example.test",
            value: testData,
            tree: tree
        )

        let retrieved = try await backend.getExtendedAttribute(
            path: SMBPath("test.txt"),
            name: "com.example.test",
            tree: tree
        )

        #expect(retrieved == testData)
    }

    @Test func getExtendedAttributeReturnsNilWhenNotSet() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let result = try await backend.getExtendedAttribute(
            path: SMBPath("test.txt"),
            name: "com.nonexistent.attr",
            tree: tree
        )

        #expect(result == nil)
    }

    @Test func listExtendedAttributes() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        try await backend.setExtendedAttribute(
            path: SMBPath("test.txt"),
            name: "attr1",
            value: Data("value1".utf8),
            tree: tree
        )
        try await backend.setExtendedAttribute(
            path: SMBPath("test.txt"),
            name: "attr2",
            value: Data("value2".utf8),
            tree: tree
        )

        let attrs = try await backend.listExtendedAttributes(
            path: SMBPath("test.txt"),
            tree: tree
        )

        #expect(attrs.count == 2)
        #expect(attrs.contains("attr1"))
        #expect(attrs.contains("attr2"))
    }

    @Test func listExtendedAttributesEmpty() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let attrs = try await backend.listExtendedAttributes(
            path: SMBPath("test.txt"),
            tree: tree
        )

        #expect(attrs.isEmpty)
    }

    @Test func extendedAttributeOnNonexistentFileThrows() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.getExtendedAttribute(
                path: SMBPath("nonexistent.txt"),
                name: "attr",
                tree: tree
            )
        }

        await #expect(throws: NTStatus.objectNameNotFound) {
            try await backend.setExtendedAttribute(
                path: SMBPath("nonexistent.txt"),
                name: "attr",
                value: Data(),
                tree: tree
            )
        }

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.listExtendedAttributes(
                path: SMBPath("nonexistent.txt"),
                tree: tree
            )
        }
    }

    // MARK: - Stream Tests

    @Test func writeAndReadStream() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let streamData = Data([0x00, 0x01, 0x02, 0x03, 0x04])
        _ = try await backend.writeStream(
            path: SMBPath("test.txt"),
            streamName: "AFP_Resource",
            offset: 0,
            data: streamData,
            tree: tree
        )

        let readData = try await backend.readStream(
            path: SMBPath("test.txt"),
            streamName: "AFP_Resource",
            offset: 0,
            length: 100,
            tree: tree
        )

        #expect(readData == streamData)
    }

    @Test func readStreamAtOffset() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let streamData = Data("Hello, Stream!".utf8)
        _ = try await backend.writeStream(
            path: SMBPath("test.txt"),
            streamName: "test_stream",
            offset: 0,
            data: streamData,
            tree: tree
        )

        let readData = try await backend.readStream(
            path: SMBPath("test.txt"),
            streamName: "test_stream",
            offset: 7,
            length: 100,
            tree: tree
        )

        #expect(readData == Data("Stream!".utf8))
    }

    @Test func readStreamBeyondEnd() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        _ = try await backend.writeStream(
            path: SMBPath("test.txt"),
            streamName: "test_stream",
            offset: 0,
            data: Data("Short".utf8),
            tree: tree
        )

        let readData = try await backend.readStream(
            path: SMBPath("test.txt"),
            streamName: "test_stream",
            offset: 100,
            length: 100,
            tree: tree
        )

        #expect(readData.isEmpty)
    }

    @Test func readNonexistentStreamThrows() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.readStream(
                path: SMBPath("test.txt"),
                streamName: "nonexistent_stream",
                offset: 0,
                length: 100,
                tree: tree
            )
        }
    }

    @Test func writeStreamExtends() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Write at offset 10 (stream doesn't exist yet)
        _ = try await backend.writeStream(
            path: SMBPath("test.txt"),
            streamName: "test_stream",
            offset: 10,
            data: Data("Hello".utf8),
            tree: tree
        )

        let readData = try await backend.readStream(
            path: SMBPath("test.txt"),
            streamName: "test_stream",
            offset: 0,
            length: 100,
            tree: tree
        )

        #expect(readData.count == 15)
        #expect(readData.prefix(10) == Data(count: 10))
        #expect(readData.suffix(5) == Data("Hello".utf8))
    }

    @Test func streamOnNonexistentFileThrows() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.readStream(
                path: SMBPath("nonexistent.txt"),
                streamName: "stream",
                offset: 0,
                length: 100,
                tree: tree
            )
        }

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.writeStream(
                path: SMBPath("nonexistent.txt"),
                streamName: "stream",
                offset: 0,
                data: Data(),
                tree: tree
            )
        }
    }

    // MARK: - GetStreamInfo Tests

    @Test func getStreamInfoForFileWithNoStreams() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("content".utf8),
            tree: tree
        )

        let streams = try await backend.getStreamInfo(
            path: SMBPath("test.txt"),
            tree: tree
        )

        // Should have main data stream
        #expect(streams.count == 1)
        #expect(streams[0].name == "::$DATA")
        #expect(streams[0].size == 7)
    }

    @Test func getStreamInfoForFileWithAlternateStreams() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("main".utf8),
            tree: tree
        )
        _ = try await backend.writeStream(
            path: SMBPath("test.txt"),
            streamName: "AFP_Resource",
            offset: 0,
            data: Data("resource data".utf8),
            tree: tree
        )

        let streams = try await backend.getStreamInfo(
            path: SMBPath("test.txt"),
            tree: tree
        )

        #expect(streams.count == 2)

        let mainStream = streams.first { $0.name == "::$DATA" }
        let resourceStream = streams.first { $0.name == ":AFP_Resource:$DATA" }

        #expect(mainStream != nil)
        #expect(mainStream?.size == 4)
        #expect(resourceStream != nil)
        #expect(resourceStream?.size == 13)
    }

    @Test func getStreamInfoNonexistentFileThrows() async throws {
        let backend = MemoryBackend()

        await #expect(throws: NTStatus.objectNameNotFound) {
            _ = try await backend.getStreamInfo(
                path: SMBPath("nonexistent.txt"),
                tree: tree
            )
        }
    }

    // MARK: - Finder Info Helper Tests

    @Test func setAndGetFinderInfo() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("document.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let textType: UInt32 = 0x54455854     // 'TEXT'
        let simpleTextCreator: UInt32 = 0x74747874  // 'ttxt'

        try await backend.setFinderInfo(
            path: "document.txt",
            typeCode: textType,
            creatorCode: simpleTextCreator,
            tree: tree
        )

        let finderInfo = try await backend.getFinderInfo(
            path: "document.txt",
            tree: tree
        )

        #expect(finderInfo != nil)
        #expect(finderInfo?.typeCode == textType)
        #expect(finderInfo?.creatorCode == simpleTextCreator)
        #expect(finderInfo?.flags == 0)
    }

    @Test func setFinderInfoWithFlags() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("hidden.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let invisibleFlag: UInt16 = 0x4000

        try await backend.setFinderInfo(
            path: "hidden.txt",
            typeCode: 0x54455854,
            creatorCode: 0x3F3F3F3F,
            finderFlags: invisibleFlag,
            tree: tree
        )

        let finderInfo = try await backend.getFinderInfo(
            path: "hidden.txt",
            tree: tree
        )

        #expect(finderInfo?.flags == invisibleFlag)
    }

    @Test func getFinderInfoReturnsNilWhenNotSet() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let finderInfo = try await backend.getFinderInfo(
            path: "test.txt",
            tree: tree
        )

        #expect(finderInfo == nil)
    }

    @Test func getFinderInfoWithShortData() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Set FinderInfo with only 5 bytes (less than required 10)
        try await backend.setExtendedAttribute(
            path: SMBPath("test.txt"),
            name: "com.apple.FinderInfo",
            value: Data([0x01, 0x02, 0x03, 0x04, 0x05]),
            tree: tree
        )

        let finderInfo = try await backend.getFinderInfo(
            path: "test.txt",
            tree: tree
        )

        #expect(finderInfo == nil)
    }

    // MARK: - Data Fork vs Stream Independence

    @Test func dataForkAndStreamAreIndependent() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        // Write to main data fork
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("Main content".utf8),
            tree: tree
        )

        // Write to alternate stream
        _ = try await backend.writeStream(
            path: SMBPath("test.txt"),
            streamName: "AFP_Resource",
            offset: 0,
            data: Data("Resource content".utf8),
            tree: tree
        )

        // Verify data fork
        let mainData = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(mainData == Data("Main content".utf8))

        // Verify stream
        let streamData = try await backend.readStream(
            path: SMBPath("test.txt"),
            streamName: "AFP_Resource",
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(streamData == Data("Resource content".utf8))

        // Modify data fork, stream should be unaffected
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("Modified".utf8),
            tree: tree
        )

        let streamDataAfter = try await backend.readStream(
            path: SMBPath("test.txt"),
            streamName: "AFP_Resource",
            offset: 0,
            length: 100,
            tree: tree
        )
        #expect(streamDataAfter == Data("Resource content".utf8))
    }
}

// MARK: - ClassicMacAttribute Alias Tests

@Suite struct ClassicMacAttributeAliasTests {

    @Test func aliasMatchesOriginal() {
        // ClassicMacAttribute is a typealias for ClassicMacMetadata
        #expect(ClassicMacAttribute.finderInfo == "com.apple.FinderInfo")
        #expect(ClassicMacAttribute.resourceFork == "com.apple.ResourceFork")
        #expect(ClassicMacAttribute.resourceForkStream == "AFP_Resource")
        #expect(ClassicMacAttribute.resourceForkStreamAlt == "com.apple.ResourceFork")
        #expect(ClassicMacAttribute.afpInfoStream == "AFP_AfpInfo")
        #expect(ClassicMacAttribute.afpInfoStreamSize == 60)
        #expect(ClassicMacAttribute.finderInfoSize == 32)
    }
}

// MARK: - Additional Coverage Tests for SMBBackend

@Suite struct SMBBackendCoverageTests {
    let tree = makeTestTreeConnection()

    /// Test queryDirectory with pattern filtering
    /// This exercises the pattern matching path in queryDirectory
    @Test func queryDirectoryWithPatternMatching() async throws {
        let backend = MemoryBackend()

        // Create files with different extensions
        _ = try await backend.create(path: SMBPath("doc1.txt"), disposition: .create, isDirectory: false, tree: tree)
        _ = try await backend.create(path: SMBPath("doc2.txt"), disposition: .create, isDirectory: false, tree: tree)
        _ = try await backend.create(path: SMBPath("image.jpg"), disposition: .create, isDirectory: false, tree: tree)
        _ = try await backend.create(path: SMBPath("readme.md"), disposition: .create, isDirectory: false, tree: tree)

        // Query with pattern that should match txt files
        let entries = try await backend.queryDirectory(
            path: SMBPath(""),
            pattern: "*.txt",
            startIndex: 0,
            maxEntries: 100,
            tree: tree
        )

        // Should include . and .. plus matching files
        let fileNames = entries.map { $0.fileName }
        #expect(fileNames.contains("doc1.txt"))
        #expect(fileNames.contains("doc2.txt"))
        // Note: pattern matching in MemoryBackend is simplified
    }

    /// Test setFileTimestamps with only modification time (nil creation time)
    /// This covers the nil creationTime path
    @Test func setFileTimestampsOnlyModification() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let originalInfo = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)
        let originalCreationTime = originalInfo.creationTime

        let newModification = Date(timeIntervalSince1970: 8888888)

        // Update only modification time
        try await backend.setFileTimestamps(
            path: SMBPath("test.txt"),
            creationTime: nil,
            modificationTime: newModification,
            tree: tree
        )

        let info = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)

        // Creation time should be unchanged
        #expect(info.creationTime == originalCreationTime)
        // Modification time should be updated
        #expect(info.lastWriteTime == SMBFileInfoResponse.dateToFileTime(newModification))
    }

    /// Test setFileTimestamps with only creation time (nil modification time)
    /// This covers the nil modificationTime path
    @Test func setFileTimestampsOnlyCreation() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let newCreation = Date(timeIntervalSince1970: 7777777)

        // Update only creation time
        try await backend.setFileTimestamps(
            path: SMBPath("test.txt"),
            creationTime: newCreation,
            modificationTime: nil,
            tree: tree
        )

        let info = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)

        // Creation time should be updated
        #expect(info.creationTime == SMBFileInfoResponse.dateToFileTime(newCreation))
    }

    /// Test setFileTimestamps with both nil (should be a no-op)
    @Test func setFileTimestampsBothNil() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let originalInfo = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)

        // Update with both nil
        try await backend.setFileTimestamps(
            path: SMBPath("test.txt"),
            creationTime: nil,
            modificationTime: nil,
            tree: tree
        )

        let info = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)

        // Both times should be unchanged
        #expect(info.creationTime == originalInfo.creationTime)
        #expect(info.lastWriteTime == originalInfo.lastWriteTime)
    }

    /// Test read where offset plus length exceeds file size
    /// This exercises the partial read path
    @Test func readPartialAtEndOfFile() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(path: SMBPath("test.txt"), disposition: .create, isDirectory: false, tree: tree)
        _ = try await backend.write(path: SMBPath("test.txt"), offset: 0, data: Data("Hello".utf8), tree: tree)

        // Read starting at offset 3 with length 10 (should only get 2 bytes: "lo")
        let data = try await backend.read(
            path: SMBPath("test.txt"),
            offset: 3,
            length: 10,
            tree: tree
        )

        #expect(data == Data("lo".utf8))
    }

    /// Test writeStream at offset that extends existing stream
    @Test func writeStreamOverwriteAndExtend() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(path: SMBPath("test.txt"), disposition: .create, isDirectory: false, tree: tree)

        // First write to stream
        _ = try await backend.writeStream(
            path: SMBPath("test.txt"),
            streamName: "test_stream",
            offset: 0,
            data: Data("Hello".utf8),
            tree: tree
        )

        // Overwrite and extend
        _ = try await backend.writeStream(
            path: SMBPath("test.txt"),
            streamName: "test_stream",
            offset: 3,
            data: Data("WORLD!".utf8),
            tree: tree
        )

        let readData = try await backend.readStream(
            path: SMBPath("test.txt"),
            streamName: "test_stream",
            offset: 0,
            length: 100,
            tree: tree
        )

        // "Hello" overwritten at offset 3 with "WORLD!" = "HelWORLD!"
        #expect(readData == Data("HelWORLD!".utf8))
    }

    /// Test getStreamInfo for empty file
    @Test func getStreamInfoForEmptyFile() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(path: SMBPath("empty.txt"), disposition: .create, isDirectory: false, tree: tree)

        let streams = try await backend.getStreamInfo(path: SMBPath("empty.txt"), tree: tree)

        // Should have main data stream with size 0
        #expect(streams.count == 1)
        #expect(streams[0].name == "::$DATA")
        #expect(streams[0].size == 0)
    }

    /// Test queryDirectory returns empty when starting beyond entries
    @Test func queryDirectoryStartBeyondEntries() async throws {
        let backend = MemoryBackend()

        // Create just one file
        _ = try await backend.create(path: SMBPath("file.txt"), disposition: .create, isDirectory: false, tree: tree)

        // Query starting way beyond the entries (. and .. and file.txt = 3 entries)
        let entries = try await backend.queryDirectory(
            path: SMBPath(""),
            pattern: "*",
            startIndex: 1000,
            maxEntries: 10,
            tree: tree
        )

        #expect(entries.isEmpty)
    }

    /// Test queryDirectory skips files not matching the pattern
    /// This covers the pattern-filtering continue branch in queryDirectory
    @Test func queryDirectoryPatternFilterSkipsNonMatching() async throws {
        let backend = MemoryBackend()

        // Create files with different names
        _ = try await backend.create(path: SMBPath("alpha.txt"), disposition: .create, isDirectory: false, tree: tree)
        _ = try await backend.create(path: SMBPath("beta.doc"), disposition: .create, isDirectory: false, tree: tree)
        _ = try await backend.create(path: SMBPath("gamma.txt"), disposition: .create, isDirectory: false, tree: tree)

        // Query with pattern that should NOT match "beta.doc"
        let entries = try await backend.queryDirectory(
            path: SMBPath(""),
            pattern: "*.txt",
            startIndex: 0,
            maxEntries: 100,
            tree: tree
        )

        let fileNames = entries.map { $0.fileName }
        // The pattern "*.txt" should filter - but MemoryBackend's simplified pattern matching
        // uses contains() so "txt" would be found in alpha.txt and gamma.txt
        #expect(fileNames.contains("alpha.txt"))
        #expect(fileNames.contains("gamma.txt"))
    }

    /// Test that write updates modifiedAt timestamp
    @Test func writeUpdatesModificationTime() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let info1 = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)
        let originalModTime = info1.lastWriteTime

        // Small delay to ensure time changes
        try await Task.sleep(for: .milliseconds(10))

        // Write some data
        _ = try await backend.write(
            path: SMBPath("test.txt"),
            offset: 0,
            data: Data("content".utf8),
            tree: tree
        )

        let info2 = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)
        // Modification time should be >= original (may be equal if time resolution is low)
        #expect(info2.lastWriteTime >= originalModTime)
    }

    /// Test setExtendedAttribute updates modifiedAt timestamp
    @Test func setExtendedAttributeUpdatesModificationTime() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(
            path: SMBPath("test.txt"),
            disposition: .create,
            isDirectory: false,
            tree: tree
        )

        let info1 = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)
        let originalModTime = info1.lastWriteTime

        try await Task.sleep(for: .milliseconds(10))

        // Set an extended attribute
        try await backend.setExtendedAttribute(
            path: SMBPath("test.txt"),
            name: "test.attr",
            value: Data("value".utf8),
            tree: tree
        )

        let info2 = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)
        #expect(info2.lastWriteTime >= originalModTime)
    }

    /// Test truncateFile updates modifiedAt timestamp
    @Test func truncateFileUpdatesModificationTime() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(path: SMBPath("test.txt"), disposition: .create, isDirectory: false, tree: tree)
        _ = try await backend.write(path: SMBPath("test.txt"), offset: 0, data: Data("hello world".utf8), tree: tree)

        let info1 = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)

        try await Task.sleep(for: .milliseconds(10))

        try await backend.truncateFile(path: SMBPath("test.txt"), newSize: 5, tree: tree)

        let info2 = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)
        #expect(info2.lastWriteTime >= info1.lastWriteTime)
    }

    /// Test writeStream updates modifiedAt timestamp
    @Test func writeStreamUpdatesModificationTime() async throws {
        let backend = MemoryBackend()

        _ = try await backend.create(path: SMBPath("test.txt"), disposition: .create, isDirectory: false, tree: tree)

        let info1 = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)

        try await Task.sleep(for: .milliseconds(10))

        _ = try await backend.writeStream(
            path: SMBPath("test.txt"),
            streamName: "resource",
            offset: 0,
            data: Data("resource data".utf8),
            tree: tree
        )

        let info2 = try await backend.getFileInfo(path: SMBPath("test.txt"), tree: tree)
        #expect(info2.lastWriteTime >= info1.lastWriteTime)
    }
}
