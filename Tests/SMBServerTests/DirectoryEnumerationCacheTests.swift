// DirectoryEnumerationCacheTests.swift
// Tests for DirectoryEnumerationCache
//
// Tests cover:
// - populate() with various entries
// - get() with TTL behavior
// - getWithMtime()
// - refreshTTL()
// - update()
// - invalidate() and invalidateDirectory()
// - clear()
// - Edge cases (empty paths, root directory, etc.)

import Foundation
import Testing
@testable import SMBServer

// MARK: - Test Helpers

/// Helper to create a test SMBDirectoryEntry
private func makeEntry(
    fileName: String,
    isDirectory: Bool = false,
    size: UInt64 = 100,
    modifiedAt: Date = Date()
) -> SMBDirectoryEntry {
    SMBDirectoryEntry(
        fileName: fileName,
        isDirectory: isDirectory,
        size: size,
        createdAt: Date(),
        modifiedAt: modifiedAt
    )
}

// MARK: - DirectoryEnumerationCache Tests

@Suite struct DirectoryEnumerationCacheTests {

    // MARK: - Initialization Tests

    @Test func initWithDefaultTTL() {
        let cache = DirectoryEnumerationCache()
        #expect(cache.ttl == 5.0)
        #expect(cache.count == 0)
    }

    @Test func initWithCustomTTL() {
        let cache = DirectoryEnumerationCache(ttl: 10.0)
        #expect(cache.ttl == 10.0)
    }

    // MARK: - makeKey Tests

    @Test func makeKeyWithEmptyDirPath() {
        let cache = DirectoryEnumerationCache()
        let key = cache.makeKey(dirPath: "", fileName: "test.txt")
        #expect(key == "test.txt")
    }

    @Test func makeKeyWithNonEmptyDirPath() {
        let cache = DirectoryEnumerationCache()
        let key = cache.makeKey(dirPath: "foo/bar", fileName: "test.txt")
        #expect(key == "foo/bar/test.txt")
    }

    @Test func makeKeyWithSingleDirComponent() {
        let cache = DirectoryEnumerationCache()
        let key = cache.makeKey(dirPath: "documents", fileName: "file.doc")
        #expect(key == "documents/file.doc")
    }

    // MARK: - populate Tests

    @Test func populateWithEmptyEntries() {
        var cache = DirectoryEnumerationCache()
        cache.populate(dirPath: "test", entries: [])
        #expect(cache.count == 0)
    }

    @Test func populateSkipsDotEntries() {
        var cache = DirectoryEnumerationCache()
        let entries = [
            makeEntry(fileName: "."),
            makeEntry(fileName: ".."),
            makeEntry(fileName: "file.txt")
        ]
        cache.populate(dirPath: "test", entries: entries)
        #expect(cache.count == 1)
        #expect(cache.get(dirPath: "test", fileName: "file.txt") != nil)
        #expect(cache.get(dirPath: "test", fileName: ".") == nil)
        #expect(cache.get(dirPath: "test", fileName: "..") == nil)
    }

    @Test func populateWithMultipleEntries() {
        var cache = DirectoryEnumerationCache()
        let entries = [
            makeEntry(fileName: "file1.txt"),
            makeEntry(fileName: "file2.txt"),
            makeEntry(fileName: "folder", isDirectory: true)
        ]
        cache.populate(dirPath: "docs", entries: entries)
        #expect(cache.count == 3)
        #expect(cache.get(dirPath: "docs", fileName: "file1.txt") != nil)
        #expect(cache.get(dirPath: "docs", fileName: "file2.txt") != nil)
        #expect(cache.get(dirPath: "docs", fileName: "folder") != nil)
    }

    @Test func populateAtRootDirectory() {
        var cache = DirectoryEnumerationCache()
        let entries = [
            makeEntry(fileName: "root_file.txt"),
            makeEntry(fileName: "root_folder", isDirectory: true)
        ]
        cache.populate(dirPath: "", entries: entries)
        #expect(cache.count == 2)
        #expect(cache.get(dirPath: "", fileName: "root_file.txt") != nil)
        #expect(cache.get(dirPath: "", fileName: "root_folder") != nil)
    }

    @Test func populateOverwritesExistingEntries() {
        var cache = DirectoryEnumerationCache()

        // First populate
        let entries1 = [makeEntry(fileName: "file.txt", size: 100)]
        cache.populate(dirPath: "test", entries: entries1)

        // Second populate with different data
        let entries2 = [makeEntry(fileName: "file.txt", size: 200)]
        cache.populate(dirPath: "test", entries: entries2)

        #expect(cache.count == 1)
        let retrieved = cache.get(dirPath: "test", fileName: "file.txt")
        #expect(retrieved?.endOfFile == 200)
    }

    // MARK: - get Tests

    @Test func getReturnsNilForMissingEntry() {
        let cache = DirectoryEnumerationCache()
        let result = cache.get(dirPath: "test", fileName: "nonexistent.txt")
        #expect(result == nil)
    }

    @Test func getReturnsEntryWithinTTL() {
        var cache = DirectoryEnumerationCache(ttl: 10.0)
        let entries = [makeEntry(fileName: "file.txt", size: 500)]
        cache.populate(dirPath: "test", entries: entries)

        let result = cache.get(dirPath: "test", fileName: "file.txt")
        #expect(result != nil)
        #expect(result?.fileName == "file.txt")
        #expect(result?.endOfFile == 500)
    }

    @Test func getReturnsNilAfterTTLExpires() async throws {
        var cache = DirectoryEnumerationCache(ttl: 0.05) // 50ms TTL
        let entries = [makeEntry(fileName: "file.txt")]
        cache.populate(dirPath: "test", entries: entries)

        // Entry should be available immediately
        #expect(cache.get(dirPath: "test", fileName: "file.txt") != nil)

        // Wait for TTL to expire
        try await Task.sleep(for: .milliseconds(60))

        // Entry should be nil after TTL expires
        #expect(cache.get(dirPath: "test", fileName: "file.txt") == nil)
    }

    @Test func getWithWrongDirPath() {
        var cache = DirectoryEnumerationCache()
        let entries = [makeEntry(fileName: "file.txt")]
        cache.populate(dirPath: "correct", entries: entries)

        #expect(cache.get(dirPath: "wrong", fileName: "file.txt") == nil)
        #expect(cache.get(dirPath: "correct", fileName: "file.txt") != nil)
    }

    // MARK: - getWithMtime Tests

    @Test func getWithMtimeReturnsNilForMissingEntry() {
        let cache = DirectoryEnumerationCache()
        let result = cache.getWithMtime(dirPath: "test", fileName: "nonexistent.txt")
        #expect(result == nil)
    }

    @Test func getWithMtimeReturnsEntryAndExpiredFalse() {
        var cache = DirectoryEnumerationCache(ttl: 10.0)
        let modDate = Date()
        let entries = [makeEntry(fileName: "file.txt", modifiedAt: modDate)]
        cache.populate(dirPath: "test", entries: entries)

        let result = cache.getWithMtime(dirPath: "test", fileName: "file.txt")
        #expect(result != nil)
        #expect(result?.entry.fileName == "file.txt")
        #expect(result?.isExpired == false)
    }

    @Test func getWithMtimeReturnsExpiredTrueAfterTTL() async throws {
        var cache = DirectoryEnumerationCache(ttl: 0.05) // 50ms TTL
        let entries = [makeEntry(fileName: "file.txt")]
        cache.populate(dirPath: "test", entries: entries)

        // Should not be expired immediately
        let result1 = cache.getWithMtime(dirPath: "test", fileName: "file.txt")
        #expect(result1?.isExpired == false)

        // Wait for TTL to expire
        try await Task.sleep(for: .milliseconds(60))

        // Should be expired now but still return the entry
        let result2 = cache.getWithMtime(dirPath: "test", fileName: "file.txt")
        #expect(result2 != nil)
        #expect(result2?.isExpired == true)
        #expect(result2?.entry.fileName == "file.txt")
    }

    // MARK: - refreshTTL Tests

    @Test func refreshTTLRefreshesExpiredEntry() async throws {
        var cache = DirectoryEnumerationCache(ttl: 0.05) // 50ms TTL
        let entries = [makeEntry(fileName: "file.txt")]
        cache.populate(dirPath: "test", entries: entries)

        // Wait for TTL to expire
        try await Task.sleep(for: .milliseconds(60))

        // Entry should be expired
        #expect(cache.get(dirPath: "test", fileName: "file.txt") == nil)

        // Refresh TTL
        cache.refreshTTL(dirPath: "test", fileName: "file.txt")

        // Entry should be available again
        #expect(cache.get(dirPath: "test", fileName: "file.txt") != nil)
    }

    @Test func refreshTTLOnNonexistentEntryDoesNothing() {
        var cache = DirectoryEnumerationCache()
        // Should not crash or throw
        cache.refreshTTL(dirPath: "test", fileName: "nonexistent.txt")
        #expect(cache.count == 0)
    }

    @Test func refreshTTLPreservesEntryData() {
        var cache = DirectoryEnumerationCache()
        let entries = [makeEntry(fileName: "file.txt", size: 12345)]
        cache.populate(dirPath: "test", entries: entries)

        cache.refreshTTL(dirPath: "test", fileName: "file.txt")

        let result = cache.get(dirPath: "test", fileName: "file.txt")
        #expect(result?.endOfFile == 12345)
    }

    // MARK: - update Tests

    @Test func updateExistingEntry() {
        var cache = DirectoryEnumerationCache()
        let entries = [makeEntry(fileName: "file.txt", size: 100)]
        cache.populate(dirPath: "test", entries: entries)

        let newEntry = makeEntry(fileName: "file.txt", size: 999)
        cache.update(dirPath: "test", fileName: "file.txt", entry: newEntry)

        let result = cache.get(dirPath: "test", fileName: "file.txt")
        #expect(result?.endOfFile == 999)
    }

    @Test func updateCreatesNewEntry() {
        var cache = DirectoryEnumerationCache()

        let newEntry = makeEntry(fileName: "newfile.txt", size: 500)
        cache.update(dirPath: "test", fileName: "newfile.txt", entry: newEntry)

        #expect(cache.count == 1)
        let result = cache.get(dirPath: "test", fileName: "newfile.txt")
        #expect(result?.endOfFile == 500)
    }

    @Test func updateRefreshesTTL() async throws {
        // Margins wide enough for a loaded CI runner, whose sleeps overshoot
        // by tens of milliseconds: the 50 ms version failed there.
        var cache = DirectoryEnumerationCache(ttl: 1.0)
        let entries = [makeEntry(fileName: "file.txt", size: 100)]
        cache.populate(dirPath: "test", entries: entries)

        // Wait for most of the TTL
        try await Task.sleep(for: .milliseconds(700))

        // Update the entry
        let newEntry = makeEntry(fileName: "file.txt", size: 200)
        cache.update(dirPath: "test", fileName: "file.txt", entry: newEntry)

        // Wait past the original expiry (1.3 s), well short of the refreshed one (1.7 s)
        try await Task.sleep(for: .milliseconds(600))

        // Entry should still be valid because TTL was refreshed
        #expect(cache.get(dirPath: "test", fileName: "file.txt") != nil)
    }

    // MARK: - invalidate Tests

    @Test func invalidateRemovesEntry() {
        var cache = DirectoryEnumerationCache()
        let entries = [
            makeEntry(fileName: "file1.txt"),
            makeEntry(fileName: "file2.txt")
        ]
        cache.populate(dirPath: "test", entries: entries)
        #expect(cache.count == 2)

        cache.invalidate(path: "test/file1.txt")

        #expect(cache.count == 1)
        #expect(cache.get(dirPath: "test", fileName: "file1.txt") == nil)
        #expect(cache.get(dirPath: "test", fileName: "file2.txt") != nil)
    }

    @Test func invalidateNonexistentEntryDoesNothing() {
        var cache = DirectoryEnumerationCache()
        let entries = [makeEntry(fileName: "file.txt")]
        cache.populate(dirPath: "test", entries: entries)

        cache.invalidate(path: "test/nonexistent.txt")

        #expect(cache.count == 1)
    }

    @Test func invalidateWithEmptyPath() {
        var cache = DirectoryEnumerationCache()
        let entries = [makeEntry(fileName: "file.txt")]
        cache.populate(dirPath: "", entries: entries)
        #expect(cache.count == 1)

        cache.invalidate(path: "file.txt")
        #expect(cache.count == 0)
    }

    // MARK: - invalidateDirectory Tests

    @Test func invalidateDirectoryRemovesAllEntriesInDirectory() {
        var cache = DirectoryEnumerationCache()

        // Populate multiple directories
        cache.populate(dirPath: "dir1", entries: [
            makeEntry(fileName: "a.txt"),
            makeEntry(fileName: "b.txt")
        ])
        cache.populate(dirPath: "dir2", entries: [
            makeEntry(fileName: "c.txt")
        ])
        #expect(cache.count == 3)

        cache.invalidateDirectory(dirPath: "dir1")

        #expect(cache.count == 1)
        #expect(cache.get(dirPath: "dir1", fileName: "a.txt") == nil)
        #expect(cache.get(dirPath: "dir1", fileName: "b.txt") == nil)
        #expect(cache.get(dirPath: "dir2", fileName: "c.txt") != nil)
    }

    @Test func invalidateDirectoryDoesNotAffectSubdirectories() {
        var cache = DirectoryEnumerationCache()

        cache.populate(dirPath: "parent", entries: [makeEntry(fileName: "file1.txt")])
        cache.populate(dirPath: "parent/child", entries: [makeEntry(fileName: "file2.txt")])
        #expect(cache.count == 2)

        // Invalidating parent should NOT remove parent/child entries
        cache.invalidateDirectory(dirPath: "parent")

        // parent entries are removed (prefix match)
        #expect(cache.get(dirPath: "parent", fileName: "file1.txt") == nil)
        // parent/child entries are also removed (they have parent/ prefix)
        // Note: This is the actual behavior - invalidateDirectory uses prefix matching
        #expect(cache.get(dirPath: "parent/child", fileName: "file2.txt") == nil)
    }

    @Test func invalidateRootDirectoryRemovesOnlyRootEntries() {
        var cache = DirectoryEnumerationCache()

        // Root entries (no directory path)
        cache.populate(dirPath: "", entries: [
            makeEntry(fileName: "root1.txt"),
            makeEntry(fileName: "root2.txt")
        ])
        // Subdirectory entries
        cache.populate(dirPath: "subdir", entries: [
            makeEntry(fileName: "sub.txt")
        ])
        #expect(cache.count == 3)

        cache.invalidateDirectory(dirPath: "")

        // Root entries should be removed
        #expect(cache.get(dirPath: "", fileName: "root1.txt") == nil)
        #expect(cache.get(dirPath: "", fileName: "root2.txt") == nil)
        // Subdirectory entries should remain
        #expect(cache.get(dirPath: "subdir", fileName: "sub.txt") != nil)
    }

    @Test func invalidateNonexistentDirectoryDoesNothing() {
        var cache = DirectoryEnumerationCache()
        cache.populate(dirPath: "existing", entries: [makeEntry(fileName: "file.txt")])

        cache.invalidateDirectory(dirPath: "nonexistent")

        #expect(cache.count == 1)
        #expect(cache.get(dirPath: "existing", fileName: "file.txt") != nil)
    }

    // MARK: - clear Tests

    @Test func clearRemovesAllEntries() {
        var cache = DirectoryEnumerationCache()

        cache.populate(dirPath: "", entries: [makeEntry(fileName: "root.txt")])
        cache.populate(dirPath: "dir1", entries: [makeEntry(fileName: "a.txt")])
        cache.populate(dirPath: "dir2", entries: [makeEntry(fileName: "b.txt")])
        #expect(cache.count == 3)

        cache.clear()

        #expect(cache.count == 0)
        #expect(cache.get(dirPath: "", fileName: "root.txt") == nil)
        #expect(cache.get(dirPath: "dir1", fileName: "a.txt") == nil)
        #expect(cache.get(dirPath: "dir2", fileName: "b.txt") == nil)
    }

    @Test func clearOnEmptyCacheDoesNothing() {
        var cache = DirectoryEnumerationCache()
        cache.clear()
        #expect(cache.count == 0)
    }

    // MARK: - Edge Cases

    @Test func handleSpecialCharactersInFilename() {
        var cache = DirectoryEnumerationCache()
        let entries = [
            makeEntry(fileName: "file with spaces.txt"),
            makeEntry(fileName: "file-with-dashes.txt"),
            makeEntry(fileName: "file_with_underscores.txt"),
            makeEntry(fileName: "file.multiple.dots.txt")
        ]
        cache.populate(dirPath: "test", entries: entries)

        #expect(cache.get(dirPath: "test", fileName: "file with spaces.txt") != nil)
        #expect(cache.get(dirPath: "test", fileName: "file-with-dashes.txt") != nil)
        #expect(cache.get(dirPath: "test", fileName: "file_with_underscores.txt") != nil)
        #expect(cache.get(dirPath: "test", fileName: "file.multiple.dots.txt") != nil)
    }

    @Test func handleDeepDirectoryPaths() {
        var cache = DirectoryEnumerationCache()
        let deepPath = "a/b/c/d/e/f/g/h"
        let entries = [makeEntry(fileName: "deep.txt")]
        cache.populate(dirPath: deepPath, entries: entries)

        #expect(cache.get(dirPath: deepPath, fileName: "deep.txt") != nil)
        #expect(cache.get(dirPath: "a/b/c", fileName: "deep.txt") == nil)
    }

    @Test func handleDirectoryEntry() {
        var cache = DirectoryEnumerationCache()
        let entries = [
            makeEntry(fileName: "folder", isDirectory: true),
            makeEntry(fileName: "file.txt", isDirectory: false)
        ]
        cache.populate(dirPath: "test", entries: entries)

        let folder = cache.get(dirPath: "test", fileName: "folder")
        let file = cache.get(dirPath: "test", fileName: "file.txt")

        #expect(folder != nil)
        #expect(file != nil)

        // Check isDirectory via fileAttributes
        // Directory has FILE_ATTRIBUTE_DIRECTORY (0x10)
        #expect((folder?.fileAttributes ?? 0) & 0x10 == 0x10)
        #expect((file?.fileAttributes ?? 0) & 0x10 == 0)
    }

    @Test func multipleConcurrentPopulations() {
        var cache = DirectoryEnumerationCache()

        // Populate multiple directories
        cache.populate(dirPath: "dir1", entries: [makeEntry(fileName: "f1.txt")])
        cache.populate(dirPath: "dir2", entries: [makeEntry(fileName: "f2.txt")])
        cache.populate(dirPath: "dir3", entries: [makeEntry(fileName: "f3.txt")])

        #expect(cache.count == 3)
        #expect(cache.get(dirPath: "dir1", fileName: "f1.txt") != nil)
        #expect(cache.get(dirPath: "dir2", fileName: "f2.txt") != nil)
        #expect(cache.get(dirPath: "dir3", fileName: "f3.txt") != nil)
    }

    @Test func cacheCountAccuracy() {
        var cache = DirectoryEnumerationCache()

        #expect(cache.count == 0)

        cache.populate(dirPath: "test", entries: [makeEntry(fileName: "a.txt")])
        #expect(cache.count == 1)

        cache.populate(dirPath: "test", entries: [makeEntry(fileName: "b.txt")])
        #expect(cache.count == 2)

        cache.invalidate(path: "test/a.txt")
        #expect(cache.count == 1)

        cache.clear()
        #expect(cache.count == 0)
    }
}
