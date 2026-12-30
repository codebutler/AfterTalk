// AFPServerVolumeTests.swift
// Tests for AFP server volume types and local filesystem volume

import Testing
import Foundation
@testable import AFPServer

@Suite("AFP Volume Error Tests")
struct AFPVolumeErrorTests {
    @Test("AFPVolumeError static errors")
    func testStaticErrors() {
        #expect(AFPVolumeError.objectNotFound.resultCode == AFPServerResultCode.objectNotFound.rawValue)
        #expect(AFPVolumeError.dirNotFound.resultCode == AFPServerResultCode.dirNotFound.rawValue)
        #expect(AFPVolumeError.objectExists.resultCode == AFPServerResultCode.objectExists.rawValue)
        #expect(AFPVolumeError.accessDenied.resultCode == AFPServerResultCode.accessDenied.rawValue)
        #expect(AFPVolumeError.volLocked.resultCode == AFPServerResultCode.volLocked.rawValue)
        #expect(AFPVolumeError.dirNotEmpty.resultCode == AFPServerResultCode.dirNotEmpty.rawValue)
    }

    @Test("AFPVolumeError custom error")
    func testCustomError() {
        let error = AFPVolumeError(.miscErr, "Test message")
        #expect(error.resultCode == AFPServerResultCode.miscErr.rawValue)
        #expect(error.message == "Test message")
    }
}

@Suite("Volume Info Tests")
struct VolumeInfoTests {
    @Test("VolumeInfo default values")
    func testDefaultValues() {
        let info = VolumeInfo()

        #expect(info.attributes == 0)
        #expect(info.creationDate == 0)
        #expect(info.modificationDate == 0)
        #expect(info.freeBytes == 0)
        #expect(info.totalBytes == 0)
        #expect(info.blockSize == 4096)
    }

    @Test("VolumeInfo custom values")
    func testCustomValues() {
        var info = VolumeInfo()
        info.attributes = 0x0001
        info.creationDate = 123456
        info.modificationDate = 654321
        info.freeBytes = 1_000_000_000
        info.totalBytes = 10_000_000_000
        info.blockSize = 8192

        #expect(info.attributes == 0x0001)
        #expect(info.creationDate == 123456)
        #expect(info.modificationDate == 654321)
        #expect(info.freeBytes == 1_000_000_000)
        #expect(info.totalBytes == 10_000_000_000)
        #expect(info.blockSize == 8192)
    }
}

@Suite("Server File Info Tests")
struct ServerFileInfoTests {
    @Test("ServerFileInfo default values")
    func testDefaultValues() {
        let info = ServerFileInfo()

        #expect(info.nodeID == 0)
        #expect(info.parentDirectoryID == 0)
        #expect(info.isDirectory == false)
        #expect(info.name == "")
        #expect(info.attributes == 0)
        #expect(info.creationDate == 0)
        #expect(info.modificationDate == 0)
        #expect(info.finderInfo.count == 32)
        #expect(info.dataForkLength == 0)
        #expect(info.resourceForkLength == 0)
        #expect(info.offspringCount == 0)
    }

    @Test("ServerFileInfo file configuration")
    func testFileConfiguration() {
        var info = ServerFileInfo()
        info.nodeID = 42
        info.parentDirectoryID = 2
        info.isDirectory = false
        info.name = "TestFile.txt"
        info.dataForkLength = 1024
        info.resourceForkLength = 512

        #expect(info.nodeID == 42)
        #expect(info.parentDirectoryID == 2)
        #expect(info.isDirectory == false)
        #expect(info.name == "TestFile.txt")
        #expect(info.dataForkLength == 1024)
        #expect(info.resourceForkLength == 512)
    }

    @Test("ServerFileInfo directory configuration")
    func testDirectoryConfiguration() {
        var info = ServerFileInfo()
        info.nodeID = 100
        info.parentDirectoryID = 2
        info.isDirectory = true
        info.name = "TestFolder"
        info.offspringCount = 5

        #expect(info.nodeID == 100)
        #expect(info.parentDirectoryID == 2)
        #expect(info.isDirectory == true)
        #expect(info.name == "TestFolder")
        #expect(info.offspringCount == 5)
    }
}

@Suite("Local Filesystem Volume Tests")
struct LocalFilesystemVolumeTests {
    @Test("LocalFilesystemVolume initialization")
    func testInitialization() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir,
            readOnly: false
        )

        #expect(volume.name == "TestVolume")
        #expect(volume.volumeID == 1)
        #expect(volume.isReadOnly == false)
    }

    @Test("The volume root reports how many items it holds, like any folder")
    func testRootOffspringCount() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let folder = tempDir.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        for name in ["One.txt", "Two.txt", "._Two.txt", "Folder/Three.txt"] {
            try Data("x".utf8).write(to: tempDir.appendingPathComponent(name))
        }
        // Links that dangle or lead out of the share are not listed, so they are not counted.
        for (name, target) in [("Inside", "One.txt"), ("Dangling", "Missing"), ("Outside", "/")] {
            for folder in [tempDir, folder] {
                try FileManager.default.createSymbolicLink(
                    atPath: folder.appendingPathComponent(name).path,
                    withDestinationPath: target == "One.txt" ? tempDir.appendingPathComponent(target).path : target)
            }
        }

        let volume = LocalFilesystemVolume(name: "Test", volumeID: 1, rootPath: tempDir, readOnly: false)

        let root = try await volume.getFileDirParams(directoryID: 2, path: "")
        #expect(root.offspringCount == 4)
        let listed = try await volume.enumerate(directoryID: 2, path: "")
        #expect(listed.count == 4)
        let inner = try await volume.getFileDirParams(directoryID: 2, path: "Folder")
        #expect(inner.offspringCount == 2)

        // Sharing the folder through a link changes nothing.
        let link = tempDir.appendingPathExtension("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tempDir)
        defer { try? FileManager.default.removeItem(at: link) }
        let linked = LocalFilesystemVolume(name: "Test", volumeID: 1, rootPath: link, readOnly: false)
        #expect(try await linked.getFileDirParams(directoryID: 2, path: "").offspringCount == 4)
    }

    @Test("A link to a folder inside the share lists the folder's items under the link")
    func testLinkedFolderListing() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let photos = tempDir.appendingPathComponent("Photos")
        let album = tempDir.appendingPathComponent("Album")
        try FileManager.default.createDirectory(
            at: photos.appendingPathComponent("Trip"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try Data("one".utf8).write(to: photos.appendingPathComponent("One.jpg"))
        try Data("two".utf8).write(to: photos.appendingPathComponent("Trip/Two.jpg"))
        try FileManager.default.createSymbolicLink(atPath: album.path, withDestinationPath: "Photos")

        let volume = LocalFilesystemVolume(name: "Test", volumeID: 1, rootPath: tempDir, readOnly: false)

        let folder = try await volume.getFileDirParams(directoryID: 2, path: "Album")
        #expect(folder.isDirectory)
        let listed = try await volume.enumerate(directoryID: folder.nodeID, path: "")
        #expect(listed.map(\.name).sorted() == ["One.jpg", "Trip"])
        #expect(listed.count == Int(folder.offspringCount))
        #expect(listed.allSatisfy { $0.parentDirectoryID == folder.nodeID })

        // A folder below the link opens by its ID, the way the Finder walks down.
        let trip = try #require(listed.first { $0.name == "Trip" })
        #expect(try await volume.enumerate(directoryID: trip.nodeID, path: "").map(\.name) == ["Two.jpg"])
    }

    @Test("LocalFilesystemVolume read-only mode")
    func testReadOnlyMode() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let volume = LocalFilesystemVolume(
            name: "ReadOnlyVolume",
            volumeID: 2,
            rootPath: tempDir,
            readOnly: true
        )

        #expect(volume.isReadOnly == true)

        // Attempting to create should fail
        do {
            try await volume.createFile(directoryID: 2, name: "test.txt")
            Issue.record("Expected volLocked error")
        } catch let error as AFPVolumeError {
            #expect(error.resultCode == AFPServerResultCode.volLocked.rawValue)
        }
    }

    @Test("LocalFilesystemVolume getVolumeInfo")
    func testGetVolumeInfo() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir
        )

        let info = try await volume.getVolumeInfo()

        // Should have some reasonable values
        #expect(info.totalBytes > 0)
        #expect(info.blockSize > 0)
    }

    @Test("LocalFilesystemVolume enumerate empty directory")
    func testEnumerateEmpty() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir
        )

        let items = try await volume.enumerate(directoryID: 2, path: "")
        #expect(items.isEmpty)
    }

    @Test("LocalFilesystemVolume enumerate with files")
    func testEnumerateWithFiles() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create test files
        try "Hello".write(to: tempDir.appendingPathComponent("file1.txt"), atomically: true, encoding: .utf8)
        try "World".write(to: tempDir.appendingPathComponent("file2.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent("subdir"),
            withIntermediateDirectories: false
        )

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir
        )

        let items = try await volume.enumerate(directoryID: 2, path: "")

        #expect(items.count == 3)

        let names = Set(items.map { $0.name })
        #expect(names.contains("file1.txt"))
        #expect(names.contains("file2.txt"))
        #expect(names.contains("subdir"))

        // Check that subdir is marked as directory
        let subdir = items.first { $0.name == "subdir" }
        #expect(subdir?.isDirectory == true)
    }

    @Test("LocalFilesystemVolume create and delete file")
    func testCreateAndDeleteFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir
        )

        // Create
        try await volume.createFile(directoryID: 2, name: "newfile.txt")
        #expect(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("newfile.txt").path))

        // Delete
        try await volume.delete(directoryID: 2, path: "newfile.txt")
        #expect(!FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("newfile.txt").path))
    }

    @Test("LocalFilesystemVolume create and delete directory")
    func testCreateAndDeleteDirectory() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir
        )

        // Create
        let nodeID = try await volume.createDirectory(directoryID: 2, name: "newdir")
        #expect(nodeID > 2)

        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: tempDir.appendingPathComponent("newdir").path,
            isDirectory: &isDir
        )
        #expect(exists)
        #expect(isDir.boolValue)

        // Delete
        try await volume.delete(directoryID: 2, path: "newdir")
        #expect(!FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("newdir").path))
    }

    @Test("LocalFilesystemVolume rename file")
    func testRenameFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try "content".write(to: tempDir.appendingPathComponent("old.txt"), atomically: true, encoding: .utf8)

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir
        )

        try await volume.rename(directoryID: 2, oldPath: "old.txt", newName: "new.txt")

        #expect(!FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("old.txt").path))
        #expect(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("new.txt").path))
    }

    @Test("LocalFilesystemVolume getFileDirParams root")
    func testGetFileDirParamsRoot() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir
        )

        let info = try await volume.getFileDirParams(directoryID: 2, path: "")

        #expect(info.nodeID == 2)
        #expect(info.parentDirectoryID == 1)
        #expect(info.isDirectory == true)
        #expect(info.name == "TestVolume")
    }

    @Test("LocalFilesystemVolume getFileDirParams file")
    func testGetFileDirParamsFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try "Hello World".write(to: tempDir.appendingPathComponent("test.txt"), atomically: true, encoding: .utf8)

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir
        )

        let info = try await volume.getFileDirParams(directoryID: 2, path: "test.txt")

        #expect(info.name == "test.txt")
        #expect(info.isDirectory == false)
        #expect(info.dataForkLength == 11)  // "Hello World" is 11 bytes
    }

    @Test("LocalFilesystemVolume fork read/write")
    func testForkReadWrite() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try "".write(to: tempDir.appendingPathComponent("test.txt"), atomically: true, encoding: .utf8)

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir
        )

        // Open for writing
        let fork = try await volume.openFork(directoryID: 2, path: "test.txt", resourceFork: false, accessMode: 0x0003)

        // Write
        let testData = Data("Hello, AFP!".utf8)
        let written = try await fork.write(offset: 0, data: testData)
        #expect(written == Int64(testData.count))

        // Read back
        let readData = try await fork.read(offset: 0, length: Int32(testData.count))
        #expect(readData == testData)

        // Check length
        let length = try await fork.getLength()
        #expect(length == Int64(testData.count))

        try await fork.close()
    }

    @Test("LocalFilesystemVolume hidden files filtered")
    func testHiddenFilesFiltered() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create visible and hidden files
        try "visible".write(to: tempDir.appendingPathComponent("visible.txt"), atomically: true, encoding: .utf8)
        try "hidden".write(to: tempDir.appendingPathComponent(".hidden"), atomically: true, encoding: .utf8)
        try "dsstore".write(to: tempDir.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)

        let volume = LocalFilesystemVolume(
            name: "TestVolume",
            volumeID: 1,
            rootPath: tempDir
        )

        let items = try await volume.enumerate(directoryID: 2, path: "")

        // Should only see visible file
        #expect(items.count == 1)
        #expect(items[0].name == "visible.txt")
    }
}

@Suite("Settable File/Dir Parameter Tests")
struct SettableFileDirParamsTests {
    @Test("Parses the parameters the bitmap names, in bitmap order")
    func testParsesInBitmapOrder() throws {
        var parameters = Data([0x00, 0x01])                       // attributes
        parameters.append(contentsOf: [0x12, 0x34, 0x56, 0x78])   // modification date
        var finderInfo = Data("FNDRERIK".utf8)
        finderInfo.append(contentsOf: [0x40, 0x00])
        finderInfo.append(Data(count: 22))
        parameters.append(finderInfo)
        let bitmap = SettableFileDirParams.attributesBit | SettableFileDirParams.modificationDateBit | SettableFileDirParams.finderInfoBit
        let params = try SettableFileDirParams(bitmap: bitmap, parameters: parameters)
        #expect(params.attributes == 1)
        #expect(params.modificationDate == 0x1234_5678)
        #expect(params.creationDate == 0)
        #expect(params.finderInfo == finderInfo)
    }

    @Test("Refuses parameters shorter than the bitmap says")
    func testRefusesShortParameters() {
        #expect(throws: AFPVolumeError.self) {
            _ = try SettableFileDirParams(bitmap: SettableFileDirParams.finderInfoBit, parameters: Data(count: 10))
        }
    }

    @Test("LocalFilesystemVolume.setFileDirParams persists 32-byte FinderInfo across getFileDirParams and rename")
    func testLocalVolumePersistsFinderInfo() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-finderinfo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let volume = LocalFilesystemVolume(name: "TestVolume", volumeID: 1, rootPath: tempDir)
        try await volume.createFile(directoryID: 2, name: "About Mac OS 8.1 Update")

        var finderInfo = Data("ttrottxt".utf8)
        finderInfo.append(contentsOf: [0x01, 0x00])
        finderInfo.append(Data(count: 22))
        var params = SettableFileDirParams()
        params.bitmap = SettableFileDirParams.finderInfoBit
        params.finderInfo = finderInfo

        try await volume.setFileDirParams(directoryID: 2, path: "About Mac OS 8.1 Update", params: params)
        let info = try await volume.getFileDirParams(directoryID: 2, path: "About Mac OS 8.1 Update")
        #expect(info.finderInfo == finderInfo)

        // FinderInfo must travel with rename
        try await volume.rename(directoryID: 2, oldPath: "About Mac OS 8.1 Update", newName: "ReadMe Renamed")
        let renamedInfo = try await volume.getFileDirParams(directoryID: 2, path: "ReadMe Renamed")
        #expect(renamedInfo.finderInfo == finderInfo)
    }

    @Test("AFPByteRangeLockTable enforces Inside AppleTalk Ch. 13 lock/unlock/conflict/release rules")
    func testByteRangeLockTableSemantics() {
        let table = AFPByteRangeLockTable()
        let key = AFPByteRangeLockTable.ForkKey(
            volumeID: 1,
            directoryID: 3,
            foldedPath: [0x54, 0x52, 0x41, 0x53, 0x48],
            isResourceFork: false
        )

        // Fork 1 acquires byte 0 (length 1)
        #expect(table.acquire(forkKey: key, sessionID: 1, forkRef: 1, start: 0, length: 1) == .noError)
        // Same fork re-locking overlapping range -> kFPRangeOverlap (-5021)
        #expect(table.acquire(forkKey: key, sessionID: 1, forkRef: 1, start: 0, length: 1) == .rangeOverlap)
        // Different fork locking overlapping range -> kFPLockErr (-5013)
        #expect(table.acquire(forkKey: key, sessionID: 1, forkRef: 2, start: 0, length: 1) == .lockErr)
        // Different fork locking adjacent byte 1 -> succeeds (Trash Can Usage Map slot probe)
        #expect(table.acquire(forkKey: key, sessionID: 1, forkRef: 2, start: 1, length: 1) == .noError)
        // Partial/mismatched unlock -> kFPRangeNotLocked (-5020)
        #expect(table.unlock(forkKey: key, sessionID: 1, forkRef: 1, start: 0, length: 2) == .rangeNotLocked)
        // Unlock by wrong fork -> kFPRangeNotLocked (-5020)
        #expect(table.unlock(forkKey: key, sessionID: 1, forkRef: 2, start: 0, length: 1) == .rangeNotLocked)
        // Exact unlock succeeds
        #expect(table.unlock(forkKey: key, sessionID: 1, forkRef: 1, start: 0, length: 1) == .noError)
        // Now fork 2 can acquire byte 0
        #expect(table.acquire(forkKey: key, sessionID: 1, forkRef: 2, start: 0, length: 1) == .noError)
        // Closing fork 2 releases all its locks
        table.release(sessionID: 1, forkRef: 2)
        #expect(table.acquire(forkKey: key, sessionID: 2, forkRef: 1, start: 0, length: 2) == .noError)
    }
}
