// WebDAVBackendTests.swift
// Tests
//
// Unit tests for WebDAV backend protocol and types

import Foundation
import Testing
@testable import WebDAVServer

// MARK: - WebDAVFileInfo Tests

@Suite(.serialized) struct WebDAVFileInfoTests {

    @Test func initWithAllParameters() {
        let modDate = Date()
        let createDate = Date().addingTimeInterval(-3600)

        let info = WebDAVFileInfo(
            href: "/test/file.txt",
            displayName: "file.txt",
            isDirectory: false,
            size: 1024,
            modificationDate: modDate,
            creationDate: createDate,
            etag: "custom-etag-123"
        )

        #expect(info.href == "/test/file.txt")
        #expect(info.displayName == "file.txt")
        #expect(!info.isDirectory)
        #expect(info.size == 1024)
        #expect(info.modificationDate == modDate)
        #expect(info.creationDate == createDate)
        #expect(info.etag == "custom-etag-123")
    }

    @Test func initWithDefaultCreationDate() {
        let modDate = Date()

        let info = WebDAVFileInfo(
            href: "/test/file.txt",
            displayName: "file.txt",
            isDirectory: false,
            size: 512,
            modificationDate: modDate
        )

        #expect(info.href == "/test/file.txt")
        #expect(info.displayName == "file.txt")
        #expect(info.size == 512)
        // Creation date should be close to now (default)
        #expect(abs(info.creationDate.timeIntervalSinceNow) < 1.0)
    }

    @Test func initWithDefaultEtag() {
        let modDate = Date(timeIntervalSince1970: 1704067200)  // 2024-01-01 00:00:00 UTC

        let info = WebDAVFileInfo(
            href: "/test/file.txt",
            displayName: "file.txt",
            isDirectory: false,
            size: 2048,
            modificationDate: modDate
        )

        // Default etag is "size-timestamp"
        #expect(info.etag == "2048-1704067200")
    }

    @Test func initWithNilEtag() {
        let modDate = Date(timeIntervalSince1970: 1704067200)

        let info = WebDAVFileInfo(
            href: "/test/file.txt",
            displayName: "file.txt",
            isDirectory: false,
            size: 100,
            modificationDate: modDate,
            etag: nil
        )

        // When etag is explicitly nil, should generate default
        #expect(info.etag == "100-1704067200")
    }

    @Test func directoryInfo() {
        let modDate = Date()

        let info = WebDAVFileInfo(
            href: "/test/folder",
            displayName: "folder",
            isDirectory: true,
            size: 0,
            modificationDate: modDate
        )

        #expect(info.isDirectory)
        #expect(info.size == 0)
        #expect(info.displayName == "folder")
    }

    @Test func largeFileSize() {
        let modDate = Date()
        let largeSize: UInt64 = 10_000_000_000  // 10 GB

        let info = WebDAVFileInfo(
            href: "/large.bin",
            displayName: "large.bin",
            isDirectory: false,
            size: largeSize,
            modificationDate: modDate
        )

        #expect(info.size == largeSize)
    }

    @Test func specialCharactersInNames() {
        let info = WebDAVFileInfo(
            href: "/path/to/file with spaces & special <chars>.txt",
            displayName: "file with spaces & special <chars>.txt",
            isDirectory: false,
            size: 100,
            modificationDate: Date()
        )

        #expect(info.href.contains("&"))
        #expect(info.href.contains("<"))
        #expect(info.displayName.contains(" "))
    }

    @Test func unicodeInNames() {
        let info = WebDAVFileInfo(
            href: "/documents/📊presentation.txt",
            displayName: "📊presentation.txt",
            isDirectory: false,
            size: 500,
            modificationDate: Date()
        )

        #expect(info.displayName.contains("📊"))
    }

    @Test func emptyHref() {
        let info = WebDAVFileInfo(
            href: "",
            displayName: "",
            isDirectory: true,
            size: 0,
            modificationDate: Date()
        )

        #expect(info.href.isEmpty)
        #expect(info.displayName.isEmpty)
    }

    @Test func rootDirectoryInfo() {
        let info = WebDAVFileInfo(
            href: "/",
            displayName: "",
            isDirectory: true,
            size: 0,
            modificationDate: Date()
        )

        #expect(info.href == "/")
        #expect(info.isDirectory)
    }
}

// MARK: - Mock Backend for Testing Default Implementations

/// A mock backend that only implements the required methods
/// Used to test the default protocol extension implementations
actor MockWebDAVBackend: WebDAVBackend {
    var files: [String: Data] = [:]
    var directories: Set<String> = ["/"]
    var connectCalled = false
    var lastConnectCredentials: (username: String, password: String)?

    func ensureConnected(username: String, password: String) async throws {
        connectCalled = true
        lastConnectCredentials = (username, password)
    }

    func getInfo(path: String) async throws -> WebDAVFileInfo {
        if directories.contains(path) {
            return WebDAVFileInfo(
                href: path,
                displayName: path.split(separator: "/").last.map(String.init) ?? "",
                isDirectory: true,
                size: 0,
                modificationDate: Date()
            )
        }
        if let data = files[path] {
            return WebDAVFileInfo(
                href: path,
                displayName: path.split(separator: "/").last.map(String.init) ?? "",
                isDirectory: false,
                size: UInt64(data.count),
                modificationDate: Date()
            )
        }
        throw WebDAVError.notFound
    }

    func readFile(path: String) async throws -> Data {
        guard let data = files[path] else {
            throw WebDAVError.notFound
        }
        return data
    }

    func writeFile(path: String, data: Data) async throws -> Bool {
        let isNew = files[path] == nil
        files[path] = data
        return isNew
    }

    func delete(path: String) async throws {
        if files.removeValue(forKey: path) == nil && directories.remove(path) == nil {
            throw WebDAVError.notFound
        }
    }

    func createDirectory(path: String) async throws {
        directories.insert(path)
    }

    func createDirectoryIfNotExists(path: String, overwrite: Bool) async throws -> Bool {
        let existed = directories.contains(path)
        directories.insert(path)
        return !existed
    }

    func copy(from: String, to: String, overwrite: Bool) async throws -> Bool {
        let isNew = files[to] == nil
        if let data = files[from] {
            files[to] = data
            return isNew
        }
        throw WebDAVError.notFound
    }

    func move(from: String, to: String, overwrite: Bool) async throws -> Bool {
        let isNew = files[to] == nil
        if let data = files[from] {
            files[to] = data
            files.removeValue(forKey: from)
            return isNew
        }
        throw WebDAVError.notFound
    }

    func listProperties(path: String, depth: Int) async throws -> [WebDAVFileInfo] {
        var results: [WebDAVFileInfo] = []

        // Add self
        results.append(try await getInfo(path: path))

        if depth > 0 {
            // Add children
            let prefix = path == "/" ? "/" : path + "/"
            for filePath in files.keys where filePath.hasPrefix(prefix) {
                let remaining = filePath.dropFirst(prefix.count)
                if !remaining.contains("/") {
                    results.append(try await getInfo(path: filePath))
                }
            }
        }

        return results
    }

    func getAppleExtendedAttribute(path: String, name: String) async throws -> Data? {
        return nil
    }

    func setAppleExtendedAttribute(path: String, name: String, value: Data) async throws {
        throw WebDAVError.notFound
    }
}

// MARK: - Default Implementation Tests

@Suite(.serialized) struct WebDAVBackendDefaultImplementationTests {

    @Test func readFileRangeFullFile() async throws {
        let backend = MockWebDAVBackend()
        let testData = Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
        _ = try await backend.writeFile(path: "/test.bin", data: testData)

        let result = try await backend.readFileRange(path: "/test.bin", start: 0, end: 9)

        #expect(result == testData)
    }

    @Test func readFileRangePartial() async throws {
        let backend = MockWebDAVBackend()
        let testData = Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
        _ = try await backend.writeFile(path: "/test.bin", data: testData)

        let result = try await backend.readFileRange(path: "/test.bin", start: 2, end: 5)

        #expect(result == Data([2, 3, 4, 5]))
    }

    @Test func readFileRangeFromStart() async throws {
        let backend = MockWebDAVBackend()
        let testData = Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
        _ = try await backend.writeFile(path: "/test.bin", data: testData)

        let result = try await backend.readFileRange(path: "/test.bin", start: 0, end: 3)

        #expect(result == Data([0, 1, 2, 3]))
    }

    @Test func readFileRangeToEnd() async throws {
        let backend = MockWebDAVBackend()
        let testData = Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
        _ = try await backend.writeFile(path: "/test.bin", data: testData)

        let result = try await backend.readFileRange(path: "/test.bin", start: 7, end: 9)

        #expect(result == Data([7, 8, 9]))
    }

    @Test func readFileRangeEndBeyondFile() async throws {
        let backend = MockWebDAVBackend()
        let testData = Data([0, 1, 2, 3, 4])
        _ = try await backend.writeFile(path: "/test.bin", data: testData)

        // Request range that extends beyond file
        let result = try await backend.readFileRange(path: "/test.bin", start: 2, end: 100)

        // Should clamp to actual end
        #expect(result == Data([2, 3, 4]))
    }

    @Test func readFileRangeStartBeyondFile() async throws {
        let backend = MockWebDAVBackend()
        let testData = Data([0, 1, 2, 3, 4])
        _ = try await backend.writeFile(path: "/test.bin", data: testData)

        // Request range starting beyond file
        let result = try await backend.readFileRange(path: "/test.bin", start: 100, end: 200)

        // Should return empty
        #expect(result.isEmpty)
    }

    @Test func readFileRangeSingleByte() async throws {
        let backend = MockWebDAVBackend()
        let testData = Data([0, 1, 2, 3, 4])
        _ = try await backend.writeFile(path: "/test.bin", data: testData)

        let result = try await backend.readFileRange(path: "/test.bin", start: 2, end: 2)

        #expect(result == Data([2]))
    }

    @Test func readFileRangeEmptyFile() async throws {
        let backend = MockWebDAVBackend()
        _ = try await backend.writeFile(path: "/empty.bin", data: Data())

        let result = try await backend.readFileRange(path: "/empty.bin", start: 0, end: 0)

        #expect(result.isEmpty)
    }

    @Test func readFileRangeNotFound() async throws {
        let backend = MockWebDAVBackend()

        do {
            _ = try await backend.readFileRange(path: "/nonexistent.bin", start: 0, end: 10)
            Issue.record("Should have thrown notFound")
        } catch WebDAVError.notFound {
            // Expected
        }
    }
}

// MARK: - Mock Backend Functionality Tests

@Suite(.serialized) struct MockBackendTests {

    @Test func ensureConnectedStoresCredentials() async throws {
        let backend = MockWebDAVBackend()

        try await backend.ensureConnected(username: "testuser", password: "testpass")

        let connected = await backend.connectCalled
        let credentials = await backend.lastConnectCredentials

        #expect(connected)
        #expect(credentials?.username == "testuser")
        #expect(credentials?.password == "testpass")
    }

    @Test func getInfoForFile() async throws {
        let backend = MockWebDAVBackend()
        let testData = Data([1, 2, 3, 4, 5])
        _ = try await backend.writeFile(path: "/test/file.txt", data: testData)

        let info = try await backend.getInfo(path: "/test/file.txt")

        #expect(info.href == "/test/file.txt")
        #expect(!info.isDirectory)
        #expect(info.size == 5)
    }

    @Test func getInfoForDirectory() async throws {
        let backend = MockWebDAVBackend()
        try await backend.createDirectory(path: "/mydir")

        let info = try await backend.getInfo(path: "/mydir")

        #expect(info.isDirectory)
    }

    @Test func getInfoNotFound() async throws {
        let backend = MockWebDAVBackend()

        do {
            _ = try await backend.getInfo(path: "/nonexistent")
            Issue.record("Should have thrown notFound")
        } catch WebDAVError.notFound {
            // Expected
        }
    }

    @Test func listPropertiesDepthZero() async throws {
        let backend = MockWebDAVBackend()
        _ = try await backend.writeFile(path: "/file1.txt", data: Data())
        _ = try await backend.writeFile(path: "/file2.txt", data: Data())

        let results = try await backend.listProperties(path: "/", depth: 0)

        // Should only include root
        #expect(results.count == 1)
        #expect(results[0].href == "/")
    }

    @Test func listPropertiesDepthOne() async throws {
        let backend = MockWebDAVBackend()
        _ = try await backend.writeFile(path: "/file1.txt", data: Data())
        _ = try await backend.writeFile(path: "/file2.txt", data: Data())

        let results = try await backend.listProperties(path: "/", depth: 1)

        // Should include root and children
        #expect(results.count >= 1)
    }
}
