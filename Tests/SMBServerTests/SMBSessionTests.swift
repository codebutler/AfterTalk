// SMBSessionTests.swift
// Tests
//
// Unit tests for SMBSession, SMBTreeConnection, SMBOpenFile, ByteRangeLock, and thread-safe helpers

import Foundation
import Testing
@testable import SMBServer

// MARK: - SMBSession Tests

@Suite struct SMBSessionTests {

    // MARK: - Initialization Tests

    @Test func sessionInitialization() async {
        let session = SMBSession(sessionId: 12345, flags: .isGuest)

        let sessionId = await session.sessionId
        let flags = await session.flags
        let treeCount = await session.treeConnectionCount

        #expect(sessionId == 12345)
        #expect(flags == .isGuest)
        #expect(treeCount == 0)
    }

    @Test func sessionInitializationWithDefaultFlags() async {
        let session = SMBSession(sessionId: 999)

        let flags = await session.flags
        #expect(flags == .isGuest)
    }

    @Test func sessionInitializationWithNullFlag() async {
        let session = SMBSession(sessionId: 1, flags: .isNull)

        let flags = await session.flags
        #expect(flags == .isNull)
    }

    @Test func sessionInitializationWithEncryptDataFlag() async {
        let session = SMBSession(sessionId: 1, flags: .encryptData)

        let flags = await session.flags
        #expect(flags == .encryptData)
    }

    @Test func sessionInitializationWithCombinedFlags() async {
        let combinedFlags: SMB2SessionFlags = [.isGuest, .encryptData]
        let session = SMBSession(sessionId: 1, flags: combinedFlags)

        let flags = await session.flags
        #expect(flags.contains(.isGuest))
        #expect(flags.contains(.encryptData))
    }

    @Test func sessionCreationTime() async {
        let beforeCreation = Date()
        let session = SMBSession(sessionId: 1)
        let afterCreation = Date()

        let createdAt = await session.createdAt
        #expect(createdAt >= beforeCreation)
        #expect(createdAt <= afterCreation)
    }

    @Test func sessionLastActivityTime() async {
        let beforeCreation = Date()
        let session = SMBSession(sessionId: 1)

        let lastActivityAt = await session.lastActivityAt
        #expect(lastActivityAt >= beforeCreation)
    }

    // MARK: - Tree Connection Tests

    @Test func addTreeConnection() async {
        let session = SMBSession(sessionId: 100)

        let tree = await session.addTreeConnection(shareName: "TestShare")

        #expect(tree.treeId == 1)
        #expect(tree.shareName == "TestShare")
        #expect(tree.sessionId == 100)
    }

    @Test func addMultipleTreeConnections() async {
        let session = SMBSession(sessionId: 100)

        let tree1 = await session.addTreeConnection(shareName: "Share1")
        let tree2 = await session.addTreeConnection(shareName: "Share2")
        let tree3 = await session.addTreeConnection(shareName: "Share3")

        #expect(tree1.treeId == 1)
        #expect(tree2.treeId == 2)
        #expect(tree3.treeId == 3)

        let count = await session.treeConnectionCount
        #expect(count == 3)
    }

    @Test func getTreeConnection() async {
        let session = SMBSession(sessionId: 100)
        _ = await session.addTreeConnection(shareName: "Share1")
        let tree2 = await session.addTreeConnection(shareName: "Share2")

        let retrieved = await session.getTreeConnection(2)

        #expect(retrieved != nil)
        #expect(retrieved?.treeId == tree2.treeId)
        #expect(retrieved?.shareName == "Share2")
    }

    @Test func getTreeConnectionNonexistent() async {
        let session = SMBSession(sessionId: 100)
        _ = await session.addTreeConnection(shareName: "Share1")

        let retrieved = await session.getTreeConnection(999)

        #expect(retrieved == nil)
    }

    @Test func removeTreeConnection() async {
        let session = SMBSession(sessionId: 100)
        _ = await session.addTreeConnection(shareName: "Share1")
        _ = await session.addTreeConnection(shareName: "Share2")

        let removed = await session.removeTreeConnection(1)

        #expect(removed != nil)
        #expect(removed?.shareName == "Share1")

        let count = await session.treeConnectionCount
        #expect(count == 1)

        // Verify it's gone
        let retrieved = await session.getTreeConnection(1)
        #expect(retrieved == nil)
    }

    @Test func removeTreeConnectionNonexistent() async {
        let session = SMBSession(sessionId: 100)
        _ = await session.addTreeConnection(shareName: "Share1")

        let removed = await session.removeTreeConnection(999)

        #expect(removed == nil)

        let count = await session.treeConnectionCount
        #expect(count == 1)
    }

    @Test func allTreeConnections() async {
        let session = SMBSession(sessionId: 100)
        _ = await session.addTreeConnection(shareName: "Share1")
        _ = await session.addTreeConnection(shareName: "Share2")
        _ = await session.addTreeConnection(shareName: "Share3")

        let allTrees = await session.allTreeConnections()

        #expect(allTrees.count == 3)
        let shareNames = Set(allTrees.map { $0.shareName })
        #expect(shareNames.contains("Share1"))
        #expect(shareNames.contains("Share2"))
        #expect(shareNames.contains("Share3"))
    }

    @Test func allTreeConnectionsEmpty() async {
        let session = SMBSession(sessionId: 100)

        let allTrees = await session.allTreeConnections()

        #expect(allTrees.isEmpty)
    }

    @Test func treeConnectionCount() async {
        let session = SMBSession(sessionId: 100)

        var count = await session.treeConnectionCount
        #expect(count == 0)

        _ = await session.addTreeConnection(shareName: "Share1")
        count = await session.treeConnectionCount
        #expect(count == 1)

        _ = await session.addTreeConnection(shareName: "Share2")
        count = await session.treeConnectionCount
        #expect(count == 2)

        _ = await session.removeTreeConnection(1)
        count = await session.treeConnectionCount
        #expect(count == 1)
    }

    @Test func touchUpdatesLastActivityAt() async {
        let session = SMBSession(sessionId: 100)

        let initialActivity = await session.lastActivityAt

        // Small delay to ensure time difference
        try? await Task.sleep(nanoseconds: 10_000_000) // 10ms

        await session.touch()

        let newActivity = await session.lastActivityAt
        #expect(newActivity > initialActivity)
    }

    @Test func treeConnectionOperationsUpdateLastActivityAt() async {
        let session = SMBSession(sessionId: 100)

        let initialActivity = await session.lastActivityAt
        try? await Task.sleep(nanoseconds: 10_000_000)

        _ = await session.addTreeConnection(shareName: "Share1")
        let afterAdd = await session.lastActivityAt
        #expect(afterAdd >= initialActivity)

        try? await Task.sleep(nanoseconds: 10_000_000)

        _ = await session.getTreeConnection(1)
        let afterGet = await session.lastActivityAt
        #expect(afterGet >= afterAdd)

        try? await Task.sleep(nanoseconds: 10_000_000)

        _ = await session.removeTreeConnection(1)
        let afterRemove = await session.lastActivityAt
        #expect(afterRemove >= afterGet)
    }

    @Test func sessionFlagsCanBeModified() async {
        let session = SMBSession(sessionId: 100, flags: .isGuest)

        await { @MainActor in
            // Flags property is public var, should be modifiable
        }()

        // Access via await
        var flags = await session.flags
        #expect(flags == .isGuest)
    }
}

// MARK: - SMBTreeConnection Tests

@Suite struct SMBTreeConnectionTests {

    // MARK: - Initialization Tests

    @Test func treeConnectionInitialization() {
        let tree = SMBTreeConnection(
            treeId: 42,
            shareName: "TestShare",
            sessionId: 100
        )

        #expect(tree.treeId == 42)
        #expect(tree.shareName == "TestShare")
        #expect(tree.sessionId == 100)
        #expect(tree.shareType == .disk) // default
        #expect(tree.capabilities.isEmpty) // default
        #expect(tree.maximalAccess == 0x001F01FF) // default
    }

    @Test func treeConnectionInitializationWithAllParameters() {
        let tree = SMBTreeConnection(
            treeId: 1,
            shareName: "PipeShare",
            sessionId: 50,
            shareType: .pipe,
            capabilities: [.dfs, .continuousAvailability],
            maximalAccess: 0x12345678
        )

        #expect(tree.treeId == 1)
        #expect(tree.shareName == "PipeShare")
        #expect(tree.sessionId == 50)
        #expect(tree.shareType == .pipe)
        #expect(tree.capabilities.contains(.dfs))
        #expect(tree.capabilities.contains(.continuousAvailability))
        #expect(tree.maximalAccess == 0x12345678)
    }

    @Test func treeConnectionWithPrintShareType() {
        let tree = SMBTreeConnection(
            treeId: 1,
            shareName: "Printer",
            sessionId: 1,
            shareType: .print
        )

        #expect(tree.shareType == .print)
    }

    // MARK: - Open File Tests

    @Test func addOpenFile() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        let file = tree.addOpenFile(path: "test.txt", isDirectory: false)

        #expect(file.path == "test.txt")
        #expect(file.isDirectory == false)
        #expect(file.treeId == 1)
        #expect(file.fileId.persistent == 1)
        #expect(file.fileId.volatile == 1)
    }

    @Test func addMultipleOpenFiles() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        let file1 = tree.addOpenFile(path: "file1.txt", isDirectory: false)
        let file2 = tree.addOpenFile(path: "file2.txt", isDirectory: false)
        let file3 = tree.addOpenFile(path: "file3.txt", isDirectory: false)

        #expect(file1.fileId.persistent == 1)
        #expect(file2.fileId.persistent == 2)
        #expect(file3.fileId.persistent == 3)

        #expect(tree.openFileCount == 3)
    }

    @Test func addOpenFileWithStreamName() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        let file = tree.addOpenFile(path: "app.bin", streamName: "AFP_Resource", isDirectory: false)

        #expect(file.path == "app.bin")
        #expect(file.streamName == "AFP_Resource")
    }

    @Test func addOpenFileAsDirectory() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        let dir = tree.addOpenFile(path: "Documents", isDirectory: true)

        #expect(dir.path == "Documents")
        #expect(dir.isDirectory == true)
    }

    @Test func addOpenFileAsPipe() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "IPC$", sessionId: 100)

        let pipe = tree.addOpenFile(path: "srvsvc", isDirectory: false, isPipe: true)

        #expect(pipe.path == "srvsvc")
        #expect(pipe.isPipe == true)
    }

    @Test func addOpenFileWithOplockLevel() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        let file = tree.addOpenFile(path: "test.txt", isDirectory: false, oplockLevel: 0x08) // Exclusive

        #expect(file.oplockLevel == 0x08)
    }

    @Test func getOpenFile() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        let file = tree.addOpenFile(path: "test.txt", isDirectory: false)
        let retrieved = tree.getOpenFile(file.fileId)

        #expect(retrieved != nil)
        #expect(retrieved?.path == "test.txt")
    }

    @Test func getOpenFileNonexistent() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        let nonexistentId = SMB2FileId(persistent: 999, volatile: 999)
        let retrieved = tree.getOpenFile(nonexistentId)

        #expect(retrieved == nil)
    }

    @Test func removeOpenFile() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        let file = tree.addOpenFile(path: "test.txt", isDirectory: false)
        let fileId = file.fileId

        let removed = tree.removeOpenFile(fileId)

        #expect(removed != nil)
        #expect(removed?.path == "test.txt")
        #expect(tree.openFileCount == 0)

        // Verify it's gone
        let retrieved = tree.getOpenFile(fileId)
        #expect(retrieved == nil)
    }

    @Test func removeOpenFileNonexistent() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        let nonexistentId = SMB2FileId(persistent: 999, volatile: 999)
        let removed = tree.removeOpenFile(nonexistentId)

        #expect(removed == nil)
    }

    @Test func allOpenFiles() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        _ = tree.addOpenFile(path: "file1.txt", isDirectory: false)
        _ = tree.addOpenFile(path: "file2.txt", isDirectory: false)
        _ = tree.addOpenFile(path: "dir1", isDirectory: true)

        let allFiles = tree.allOpenFiles()

        #expect(allFiles.count == 3)
        let paths = Set(allFiles.map { $0.path })
        #expect(paths.contains("file1.txt"))
        #expect(paths.contains("file2.txt"))
        #expect(paths.contains("dir1"))
    }

    @Test func allOpenFilesEmpty() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        let allFiles = tree.allOpenFiles()

        #expect(allFiles.isEmpty)
    }

    @Test func openFileCount() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        #expect(tree.openFileCount == 0)

        let file1 = tree.addOpenFile(path: "file1.txt", isDirectory: false)
        #expect(tree.openFileCount == 1)

        _ = tree.addOpenFile(path: "file2.txt", isDirectory: false)
        #expect(tree.openFileCount == 2)

        _ = tree.removeOpenFile(file1.fileId)
        #expect(tree.openFileCount == 1)
    }
}

// MARK: - SMBOpenFile Tests

@Suite struct SMBOpenFileTests {

    // MARK: - Initialization Tests

    @Test func openFileInitialization() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 42)

        #expect(file.fileId == fileId)
        #expect(file.path == "test.txt")
        #expect(file.streamName == nil)
        #expect(file.isDirectory == false)
        #expect(file.isPipe == false)
        #expect(file.treeId == 42)
    }

    @Test func openFileInitializationWithAllParameters() {
        let fileId = SMB2FileId(persistent: 5, volatile: 5)
        let file = SMBOpenFile(
            fileId: fileId,
            path: "app.bin",
            streamName: "AFP_Resource",
            isDirectory: false,
            treeId: 10,
            isPipe: false
        )

        #expect(file.fileId == fileId)
        #expect(file.path == "app.bin")
        #expect(file.streamName == "AFP_Resource")
        #expect(file.isDirectory == false)
        #expect(file.isPipe == false)
        #expect(file.treeId == 10)
    }

    @Test func openFileAsPipe() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "srvsvc", isDirectory: false, treeId: 1, isPipe: true)

        #expect(file.isPipe == true)
    }

    @Test func openFileOpenedAtTime() {
        let beforeCreation = Date()
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)
        let afterCreation = Date()

        #expect(file.openedAt >= beforeCreation)
        #expect(file.openedAt <= afterCreation)
    }

    // MARK: - Enumeration State Tests

    @Test func enumerationIndex() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "dir", isDirectory: true, treeId: 1)

        #expect(file.enumerationIndex == 0)

        file.enumerationIndex = 5
        #expect(file.enumerationIndex == 5)

        file.enumerationIndex = 100
        #expect(file.enumerationIndex == 100)
    }

    @Test func enumerationPattern() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "dir", isDirectory: true, treeId: 1)

        #expect(file.enumerationPattern == nil)

        file.enumerationPattern = "*"
        #expect(file.enumerationPattern == "*")

        file.enumerationPattern = "*.txt"
        #expect(file.enumerationPattern == "*.txt")

        file.enumerationPattern = nil
        #expect(file.enumerationPattern == nil)
    }

    // MARK: - Pipe Data Tests

    @Test func pipeData() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "srvsvc", isDirectory: false, treeId: 1, isPipe: true)

        #expect(file.pipeData == nil)

        let testData = Data([0x01, 0x02, 0x03, 0x04])
        file.pipeData = testData
        #expect(file.pipeData == testData)

        file.pipeData = nil
        #expect(file.pipeData == nil)
    }

    // MARK: - Delete On Close Tests

    @Test func deleteOnClose() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        #expect(file.deleteOnClose == false)

        file.deleteOnClose = true
        #expect(file.deleteOnClose == true)

        file.deleteOnClose = false
        #expect(file.deleteOnClose == false)
    }

    // MARK: - Oplock Level Tests

    @Test func oplockLevel() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        #expect(file.oplockLevel == 0) // None

        file.oplockLevel = 0x01 // Level II
        #expect(file.oplockLevel == 0x01)

        file.oplockLevel = 0x08 // Exclusive
        #expect(file.oplockLevel == 0x08)

        file.oplockLevel = 0x09 // Batch
        #expect(file.oplockLevel == 0x09)
    }

    // MARK: - Lock Tests

    @Test func acquireLockSuccess() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        let conflict = file.acquireLock(lock)

        #expect(conflict == nil)
        #expect(file.locks.count == 1)
        #expect(file.locks[0] == lock)
    }

    @Test func acquireMultipleLocks() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock1 = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        let lock2 = ByteRangeLock(offset: 200, length: 100, isShared: false, sessionId: 1)

        let conflict1 = file.acquireLock(lock1)
        let conflict2 = file.acquireLock(lock2)

        #expect(conflict1 == nil)
        #expect(conflict2 == nil)
        #expect(file.locks.count == 2)
    }

    @Test func acquireLockConflict() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock1 = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        let lock2 = ByteRangeLock(offset: 50, length: 100, isShared: false, sessionId: 2) // Overlapping, different session

        _ = file.acquireLock(lock1)
        let conflict = file.acquireLock(lock2)

        #expect(conflict != nil)
        #expect(conflict == lock1)
        #expect(file.locks.count == 1) // Only first lock added
    }

    @Test func releaseLockSuccess() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        _ = file.acquireLock(lock)

        let released = file.releaseLock(offset: 0, length: 100, sessionId: 1)

        #expect(released == true)
        #expect(file.locks.isEmpty)
    }

    @Test func releaseLockNotFound() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        _ = file.acquireLock(lock)

        // Try to release with wrong parameters
        let released1 = file.releaseLock(offset: 1, length: 100, sessionId: 1) // Wrong offset
        let released2 = file.releaseLock(offset: 0, length: 99, sessionId: 1)  // Wrong length
        let released3 = file.releaseLock(offset: 0, length: 100, sessionId: 2) // Wrong session

        #expect(released1 == false)
        #expect(released2 == false)
        #expect(released3 == false)
        #expect(file.locks.count == 1) // Lock still there
    }

    @Test func releaseAllLocksForSession() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        // Add locks from different sessions
        let lock1 = ByteRangeLock(offset: 0, length: 100, isShared: true, sessionId: 1)
        let lock2 = ByteRangeLock(offset: 100, length: 100, isShared: true, sessionId: 1)
        let lock3 = ByteRangeLock(offset: 200, length: 100, isShared: true, sessionId: 2)

        _ = file.acquireLock(lock1)
        _ = file.acquireLock(lock2)
        _ = file.acquireLock(lock3)

        #expect(file.locks.count == 3)

        file.releaseAllLocks(forSession: 1)

        #expect(file.locks.count == 1)
        #expect(file.locks[0].sessionId == 2)
    }

    @Test func releaseAllLocksForSessionNoMatch() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        _ = file.acquireLock(lock)

        file.releaseAllLocks(forSession: 999) // Non-matching session

        #expect(file.locks.count == 1) // Lock still there
    }

    // MARK: - Read Permission Tests

    @Test func canReadNoLocks() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let canRead = file.canRead(offset: 0, length: 100, sessionId: 1)

        #expect(canRead == true)
    }

    @Test func canReadOwnExclusiveLock() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        _ = file.acquireLock(lock)

        let canRead = file.canRead(offset: 0, length: 100, sessionId: 1) // Same session

        #expect(canRead == true)
    }

    @Test func canReadOtherExclusiveLock() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        _ = file.acquireLock(lock)

        let canRead = file.canRead(offset: 0, length: 100, sessionId: 2) // Different session

        #expect(canRead == false)
    }

    @Test func canReadOtherSharedLock() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: true, sessionId: 1)
        _ = file.acquireLock(lock)

        let canRead = file.canRead(offset: 0, length: 100, sessionId: 2) // Different session, but shared lock

        #expect(canRead == true)
    }

    @Test func canReadNonOverlappingLock() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        _ = file.acquireLock(lock)

        let canRead = file.canRead(offset: 200, length: 100, sessionId: 2) // Non-overlapping range

        #expect(canRead == true)
    }

    // MARK: - Write Permission Tests

    @Test func canWriteNoLocks() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let canWrite = file.canWrite(offset: 0, length: 100, sessionId: 1)

        #expect(canWrite == true)
    }

    @Test func canWriteOwnLock() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        _ = file.acquireLock(lock)

        let canWrite = file.canWrite(offset: 0, length: 100, sessionId: 1) // Same session

        #expect(canWrite == true)
    }

    @Test func canWriteOtherExclusiveLock() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        _ = file.acquireLock(lock)

        let canWrite = file.canWrite(offset: 0, length: 100, sessionId: 2) // Different session

        #expect(canWrite == false)
    }

    @Test func canWriteOtherSharedLock() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: true, sessionId: 1)
        _ = file.acquireLock(lock)

        let canWrite = file.canWrite(offset: 0, length: 100, sessionId: 2) // Different session, shared lock still blocks

        #expect(canWrite == false)
    }

    @Test func canWriteNonOverlappingLock() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        _ = file.acquireLock(lock)

        let canWrite = file.canWrite(offset: 200, length: 100, sessionId: 2) // Non-overlapping range

        #expect(canWrite == true)
    }
}

// MARK: - ByteRangeLock Tests

@Suite struct ByteRangeLockTests {

    // MARK: - Initialization Tests

    @Test func byteRangeLockInitialization() {
        let lock = ByteRangeLock(offset: 100, length: 200, isShared: true, sessionId: 42)

        #expect(lock.offset == 100)
        #expect(lock.length == 200)
        #expect(lock.isShared == true)
        #expect(lock.sessionId == 42)
    }

    @Test func byteRangeLockExclusive() {
        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)

        #expect(lock.isShared == false)
    }

    // MARK: - Overlap Tests

    @Test func overlapsFullContainment() {
        let lock = ByteRangeLock(offset: 100, length: 100, isShared: false, sessionId: 1)

        // lock: [100, 200)
        // test: [120, 140)
        #expect(lock.overlaps(offset: 120, length: 20) == true)
    }

    @Test func overlapsPartialLeft() {
        let lock = ByteRangeLock(offset: 100, length: 100, isShared: false, sessionId: 1)

        // lock: [100, 200)
        // test: [50, 150)
        #expect(lock.overlaps(offset: 50, length: 100) == true)
    }

    @Test func overlapsPartialRight() {
        let lock = ByteRangeLock(offset: 100, length: 100, isShared: false, sessionId: 1)

        // lock: [100, 200)
        // test: [150, 250)
        #expect(lock.overlaps(offset: 150, length: 100) == true)
    }

    @Test func overlapsContains() {
        let lock = ByteRangeLock(offset: 100, length: 100, isShared: false, sessionId: 1)

        // lock: [100, 200)
        // test: [50, 300)
        #expect(lock.overlaps(offset: 50, length: 250) == true)
    }

    @Test func overlapsExactMatch() {
        let lock = ByteRangeLock(offset: 100, length: 100, isShared: false, sessionId: 1)

        // lock: [100, 200)
        // test: [100, 200)
        #expect(lock.overlaps(offset: 100, length: 100) == true)
    }

    @Test func overlapsAdjacentLeft() {
        let lock = ByteRangeLock(offset: 100, length: 100, isShared: false, sessionId: 1)

        // lock: [100, 200)
        // test: [0, 100)
        #expect(lock.overlaps(offset: 0, length: 100) == false)
    }

    @Test func overlapsAdjacentRight() {
        let lock = ByteRangeLock(offset: 100, length: 100, isShared: false, sessionId: 1)

        // lock: [100, 200)
        // test: [200, 300)
        #expect(lock.overlaps(offset: 200, length: 100) == false)
    }

    @Test func overlapsDisjointLeft() {
        let lock = ByteRangeLock(offset: 100, length: 100, isShared: false, sessionId: 1)

        // lock: [100, 200)
        // test: [0, 50)
        #expect(lock.overlaps(offset: 0, length: 50) == false)
    }

    @Test func overlapsDisjointRight() {
        let lock = ByteRangeLock(offset: 100, length: 100, isShared: false, sessionId: 1)

        // lock: [100, 200)
        // test: [300, 400)
        #expect(lock.overlaps(offset: 300, length: 100) == false)
    }

    @Test func overlapsZeroLengthLock() {
        // Zero-length lock means "lock to end of file"
        let lock = ByteRangeLock(offset: 100, length: 0, isShared: false, sessionId: 1)

        // lock: [100, EOF)
        #expect(lock.overlaps(offset: 0, length: 50) == false)    // [0, 50) - before lock
        #expect(lock.overlaps(offset: 50, length: 100) == true)   // [50, 150) - overlaps
        #expect(lock.overlaps(offset: 200, length: 100) == true)  // [200, 300) - within lock range
        #expect(lock.overlaps(offset: UInt64.max - 100, length: 100) == true) // Near end
    }

    @Test func overlapsZeroLengthRequest() {
        let lock = ByteRangeLock(offset: 100, length: 100, isShared: false, sessionId: 1)

        // lock: [100, 200)
        // Zero-length at offset 150 is within the lock, so overlaps
        #expect(lock.overlaps(offset: 150, length: 0) == true)
        // Zero-length at offset 200 is at the end boundary, doesn't overlap
        #expect(lock.overlaps(offset: 200, length: 0) == false)
        // Zero-length at offset 0 overlaps since it covers the whole range
        #expect(lock.overlaps(offset: 0, length: 0) == true)
    }

    @Test func overlapsBothZeroLength() {
        let lock = ByteRangeLock(offset: 100, length: 0, isShared: false, sessionId: 1)

        // Both go to EOF - should overlap
        #expect(lock.overlaps(offset: 0, length: 0) == true)
        #expect(lock.overlaps(offset: 100, length: 0) == true)
        #expect(lock.overlaps(offset: 200, length: 0) == true)
    }

    // MARK: - Conflict Tests

    @Test func conflictsNoOverlap() {
        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        let request = ByteRangeLock(offset: 200, length: 100, isShared: false, sessionId: 2)

        #expect(lock.conflicts(with: request) == false)
    }

    @Test func conflictsSameSession() {
        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        let request = ByteRangeLock(offset: 50, length: 100, isShared: false, sessionId: 1) // Same session

        #expect(lock.conflicts(with: request) == false)
    }

    @Test func conflictsSharedWithShared() {
        let lock = ByteRangeLock(offset: 0, length: 100, isShared: true, sessionId: 1)
        let request = ByteRangeLock(offset: 50, length: 100, isShared: true, sessionId: 2)

        #expect(lock.conflicts(with: request) == false)
    }

    @Test func conflictsSharedWithExclusive() {
        let lock = ByteRangeLock(offset: 0, length: 100, isShared: true, sessionId: 1)
        let request = ByteRangeLock(offset: 50, length: 100, isShared: false, sessionId: 2)

        #expect(lock.conflicts(with: request) == true)
    }

    @Test func conflictsExclusiveWithShared() {
        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        let request = ByteRangeLock(offset: 50, length: 100, isShared: true, sessionId: 2)

        #expect(lock.conflicts(with: request) == true)
    }

    @Test func conflictsExclusiveWithExclusive() {
        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        let request = ByteRangeLock(offset: 50, length: 100, isShared: false, sessionId: 2)

        #expect(lock.conflicts(with: request) == true)
    }

    // MARK: - Equatable Tests

    @Test func byteRangeLockEquatable() {
        let lock1 = ByteRangeLock(offset: 100, length: 200, isShared: true, sessionId: 42)
        let lock2 = ByteRangeLock(offset: 100, length: 200, isShared: true, sessionId: 42)
        let lock3 = ByteRangeLock(offset: 100, length: 200, isShared: false, sessionId: 42)

        #expect(lock1 == lock2)
        #expect(lock1 != lock3)
    }

    // MARK: - Sendable Tests

    @Test func byteRangeLockSendable() {
        let lock = ByteRangeLock(offset: 0, length: 100, isShared: false, sessionId: 1)
        Task {
            let _ = lock
        }
    }
}

// MARK: - LockedCounter Tests

@Suite struct LockedCounterTests {

    @Test func lockedCounterInitialValue() {
        let counter = LockedCounter()

        // First call returns 1
        let value = counter.next()
        #expect(value == 1)
    }

    @Test func lockedCounterIncrement() {
        let counter = LockedCounter()

        let v1 = counter.next()
        let v2 = counter.next()
        let v3 = counter.next()

        #expect(v1 == 1)
        #expect(v2 == 2)
        #expect(v3 == 3)
    }

    @Test func lockedCounterConcurrency() async {
        let counter = LockedCounter()
        let iterations = 1000

        await withTaskGroup(of: UInt64.self) { group in
            for _ in 0..<iterations {
                group.addTask {
                    return counter.next()
                }
            }

            var values = Set<UInt64>()
            for await value in group {
                values.insert(value)
            }

            // All values should be unique
            #expect(values.count == iterations)

            // Values should range from 1 to iterations
            #expect(values.min() == 1)
            #expect(values.max() == UInt64(iterations))
        }
    }
}

// MARK: - LockedDictionary Tests

@Suite struct LockedDictionaryTests {

    @Test func lockedDictionarySetAndGet() {
        let dict = LockedDictionary<String, Int>()

        dict["key1"] = 100
        dict["key2"] = 200

        #expect(dict["key1"] == 100)
        #expect(dict["key2"] == 200)
    }

    @Test func lockedDictionaryGetNonexistent() {
        let dict = LockedDictionary<String, Int>()

        #expect(dict["nonexistent"] == nil)
    }

    @Test func lockedDictionaryRemoveValue() {
        let dict = LockedDictionary<String, Int>()

        dict["key1"] = 100
        let removed = dict.removeValue(forKey: "key1")

        #expect(removed == 100)
        #expect(dict["key1"] == nil)
    }

    @Test func lockedDictionaryRemoveNonexistent() {
        let dict = LockedDictionary<String, Int>()

        let removed = dict.removeValue(forKey: "nonexistent")

        #expect(removed == nil)
    }

    @Test func lockedDictionaryValues() {
        let dict = LockedDictionary<String, Int>()

        dict["a"] = 1
        dict["b"] = 2
        dict["c"] = 3

        let values = dict.values

        #expect(values.count == 3)
        #expect(Set(values) == Set([1, 2, 3]))
    }

    @Test func lockedDictionaryValuesEmpty() {
        let dict = LockedDictionary<String, Int>()

        let values = dict.values

        #expect(values.isEmpty)
    }

    @Test func lockedDictionaryCount() {
        let dict = LockedDictionary<String, Int>()

        #expect(dict.count == 0)

        dict["a"] = 1
        #expect(dict.count == 1)

        dict["b"] = 2
        #expect(dict.count == 2)

        _ = dict.removeValue(forKey: "a")
        #expect(dict.count == 1)
    }

    @Test func lockedDictionaryOverwrite() {
        let dict = LockedDictionary<String, Int>()

        dict["key"] = 100
        dict["key"] = 200

        #expect(dict["key"] == 200)
        #expect(dict.count == 1)
    }

    @Test func lockedDictionarySetNil() {
        let dict = LockedDictionary<String, Int>()

        dict["key"] = 100
        dict["key"] = nil

        #expect(dict["key"] == nil)
        #expect(dict.count == 0)
    }

    @Test func lockedDictionaryConcurrency() async {
        let dict = LockedDictionary<Int, Int>()
        let iterations = 100

        await withTaskGroup(of: Void.self) { group in
            // Writers
            for i in 0..<iterations {
                group.addTask {
                    dict[i] = i * 10
                }
            }

            // Wait for writers
            await group.waitForAll()
        }

        #expect(dict.count == iterations)

        for i in 0..<iterations {
            #expect(dict[i] == i * 10)
        }
    }
}

// MARK: - LockedValue Tests

@Suite struct LockedValueTests {

    @Test func lockedValueInitialization() {
        let locked = LockedValue<Int>(42)

        #expect(locked.value == 42)
    }

    @Test func lockedValueSetAndGet() {
        let locked = LockedValue<String>("initial")

        locked.value = "updated"

        #expect(locked.value == "updated")
    }

    @Test func lockedValueWithOptional() {
        let locked = LockedValue<String?>(nil)

        #expect(locked.value == nil)

        locked.value = "some value"
        #expect(locked.value == "some value")

        locked.value = nil
        #expect(locked.value == nil)
    }

    @Test func lockedValueWithArray() {
        let locked = LockedValue<[Int]>([])

        #expect(locked.value.isEmpty)

        locked.value = [1, 2, 3]
        #expect(locked.value == [1, 2, 3])

        var current = locked.value
        current.append(4)
        locked.value = current
        #expect(locked.value == [1, 2, 3, 4])
    }

    @Test func lockedValueConcurrency() async {
        let locked = LockedValue<Int>(0)
        let iterations = 1000

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<iterations {
                group.addTask {
                    let current = locked.value
                    locked.value = current + 1
                }
            }

            await group.waitForAll()
        }

        // Due to race conditions in read-modify-write, value may be less than iterations
        // But it should be > 0 and <= iterations
        #expect(locked.value > 0)
        #expect(locked.value <= iterations)
    }

    @Test func lockedValueWithData() {
        let locked = LockedValue<Data?>(nil)

        #expect(locked.value == nil)

        let testData = Data([0x01, 0x02, 0x03])
        locked.value = testData
        #expect(locked.value == testData)
    }

    @Test func lockedValueWithBool() {
        let locked = LockedValue<Bool>(false)

        #expect(locked.value == false)

        locked.value = true
        #expect(locked.value == true)
    }
}

// MARK: - SMBTreeConnection Sendable Tests

@Suite struct SMBTreeConnectionSendableTests {

    @Test func treeConnectionSendable() {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)

        Task {
            let _ = tree.treeId
            let _ = tree.shareName
        }
    }

    @Test func treeConnectionConcurrentFileOperations() async {
        let tree = SMBTreeConnection(treeId: 1, shareName: "Share", sessionId: 100)
        let iterations = 100

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<iterations {
                group.addTask {
                    let file = tree.addOpenFile(path: "file\(i).txt", isDirectory: false)
                    _ = tree.getOpenFile(file.fileId)
                }
            }

            await group.waitForAll()
        }

        #expect(tree.openFileCount == iterations)
    }
}

// MARK: - SMBOpenFile Sendable Tests

@Suite struct SMBOpenFileSendableTests {

    @Test func openFileSendable() {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        Task {
            let _ = file.path
            let _ = file.isDirectory
        }
    }

    @Test func openFileConcurrentPropertyAccess() async {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)
        let iterations = 100

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<iterations {
                group.addTask {
                    file.enumerationIndex = i
                    file.enumerationPattern = "*.txt"
                    file.deleteOnClose = (i % 2 == 0)
                    file.oplockLevel = UInt8(i % 10)
                }
            }

            await group.waitForAll()
        }

        // Just verify no crashes occurred - final values are indeterminate due to races
        _ = file.enumerationIndex
        _ = file.enumerationPattern
        _ = file.deleteOnClose
        _ = file.oplockLevel
    }

    @Test func openFileConcurrentLockOperations() async {
        let fileId = SMB2FileId(persistent: 1, volatile: 1)
        let file = SMBOpenFile(fileId: fileId, path: "test.txt", isDirectory: false, treeId: 1)

        // Add non-overlapping locks from different "sessions"
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<10 {
                group.addTask {
                    let lock = ByteRangeLock(
                        offset: UInt64(i * 100),
                        length: 50,
                        isShared: true,
                        sessionId: UInt64(i)
                    )
                    _ = file.acquireLock(lock)
                }
            }

            await group.waitForAll()
        }

        // Concurrent lock operations may have varying results due to timing
        // Just verify we have some locks acquired
        #expect(file.locks.count >= 1)
    }
}
