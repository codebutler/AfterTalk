// WebDAVBackend.swift
// WebDAVServer
//
// Protocol for WebDAV storage backends

import Foundation

/// Information about a file or directory
public struct WebDAVFileInfo: Sendable {
    public let href: String
    public let displayName: String
    public let isDirectory: Bool
    public let size: UInt64
    public let modificationDate: Date
    public let creationDate: Date
    public let etag: String

    public init(
        href: String,
        displayName: String,
        isDirectory: Bool,
        size: UInt64,
        modificationDate: Date,
        creationDate: Date = Date(),
        etag: String? = nil
    ) {
        self.href = href
        self.displayName = displayName
        self.isDirectory = isDirectory
        self.size = size
        self.modificationDate = modificationDate
        self.creationDate = creationDate
        self.etag = etag ?? "\(size)-\(Int(modificationDate.timeIntervalSince1970))"
    }
}

/// Protocol for WebDAV storage backends
public protocol WebDAVBackend: Sendable {
    /// Ensure the backend is connected/authenticated with the given credentials
    /// Backends that don't require auth can provide a no-op implementation
    func ensureConnected(username: String, password: String) async throws

    /// Get information about a file or directory
    func getInfo(path: String) async throws -> WebDAVFileInfo

    /// Read file contents
    func readFile(path: String) async throws -> Data

    /// Write file contents (returns true if created, false if updated)
    func writeFile(path: String, data: Data) async throws -> Bool

    /// Delete a file or directory
    func delete(path: String) async throws

    /// Create a directory
    func createDirectory(path: String) async throws

    /// Create a directory if it doesn't exist (for shallow COPY)
    /// Returns true if created, false if it already existed (and was replaced if overwrite=true)
    func createDirectoryIfNotExists(path: String, overwrite: Bool) async throws -> Bool

    /// Copy a file or directory (returns true if created, false if replaced)
    func copy(from: String, to: String, overwrite: Bool) async throws -> Bool

    /// Move a file or directory (returns true if created, false if replaced)
    func move(from: String, to: String, overwrite: Bool) async throws -> Bool

    /// List properties for PROPFIND (depth 0 = just this item, 1 = item + children)
    func listProperties(path: String, depth: Int) async throws -> [WebDAVFileInfo]
}
