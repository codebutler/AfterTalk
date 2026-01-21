// SMBBackend.swift
// SMBServer
//
// Protocol for SMB file system operations backend

import Foundation

/// File information returned by backend operations
public struct SMBFileInfoResponse: Sendable {
    public let fileName: String
    public let isDirectory: Bool
    public let fileAttributes: UInt32
    public let creationTime: UInt64
    public let lastAccessTime: UInt64
    public let lastWriteTime: UInt64
    public let changeTime: UInt64
    public let allocationSize: UInt64
    public let endOfFile: UInt64

    public init(
        fileName: String,
        isDirectory: Bool,
        size: UInt64,
        createdAt: Date,
        modifiedAt: Date,
        accessedAt: Date? = nil
    ) {
        self.fileName = fileName
        self.isDirectory = isDirectory
        self.fileAttributes = isDirectory ? 0x10 : 0x80  // DIRECTORY or NORMAL
        self.creationTime = Self.dateToFileTime(createdAt)
        self.lastWriteTime = Self.dateToFileTime(modifiedAt)
        self.lastAccessTime = Self.dateToFileTime(accessedAt ?? modifiedAt)
        self.changeTime = self.lastWriteTime
        self.endOfFile = size
        self.allocationSize = ((size + 4095) / 4096) * 4096  // Round up to 4K
    }

    /// Convert Date to FILETIME (100-nanosecond intervals since Jan 1, 1601)
    public static func dateToFileTime(_ date: Date) -> UInt64 {
        let unixTime = date.timeIntervalSince1970
        let fileTime = (unixTime + 11644473600) * 10_000_000
        return UInt64(max(0, fileTime))
    }
}

/// Directory entry for QUERY_DIRECTORY responses
public struct SMBDirectoryEntry: Sendable {
    public let fileName: String
    public let fileId: UInt64
    public let fileAttributes: UInt32
    public let creationTime: UInt64
    public let lastAccessTime: UInt64
    public let lastWriteTime: UInt64
    public let changeTime: UInt64
    public let allocationSize: UInt64
    public let endOfFile: UInt64

    public init(
        fileName: String,
        fileId: UInt64 = 0,
        isDirectory: Bool,
        size: UInt64,
        createdAt: Date,
        modifiedAt: Date,
        accessedAt: Date? = nil
    ) {
        self.fileName = fileName
        self.fileId = fileId
        self.fileAttributes = isDirectory ? 0x10 : 0x80  // DIRECTORY or NORMAL
        self.creationTime = SMBFileInfoResponse.dateToFileTime(createdAt)
        self.lastWriteTime = SMBFileInfoResponse.dateToFileTime(modifiedAt)
        self.lastAccessTime = SMBFileInfoResponse.dateToFileTime(accessedAt ?? modifiedAt)
        self.changeTime = self.lastWriteTime
        self.endOfFile = size
        self.allocationSize = ((size + 4095) / 4096) * 4096
    }
}

/// Protocol for SMB file system operations
public protocol SMBBackend: Sendable {
    /// Create or open a file/directory
    /// - Parameters:
    ///   - path: Path relative to share root
    ///   - disposition: Create disposition (open, create, etc.)
    ///   - isDirectory: Whether to create a directory
    ///   - tree: The tree connection
    /// - Returns: File info for the created/opened file
    func create(
        path: String,
        disposition: SMB2CreateDisposition,
        isDirectory: Bool,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse

    /// Read data from a file
    /// - Parameters:
    ///   - path: Path relative to share root
    ///   - offset: Byte offset to start reading
    ///   - length: Maximum bytes to read
    ///   - tree: The tree connection
    /// - Returns: Data read from the file
    func read(
        path: String,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data

    /// Write data to a file
    /// - Parameters:
    ///   - path: Path relative to share root
    ///   - offset: Byte offset to start writing
    ///   - data: Data to write
    ///   - tree: The tree connection
    /// - Returns: Number of bytes written
    func write(
        path: String,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32

    /// Get file information
    /// - Parameters:
    ///   - path: Path relative to share root
    ///   - tree: The tree connection
    /// - Returns: File information
    func getFileInfo(
        path: String,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse

    /// Query directory contents
    /// - Parameters:
    ///   - path: Directory path relative to share root
    ///   - pattern: Search pattern (e.g., "*")
    ///   - startIndex: Index to start from (for continuation)
    ///   - maxEntries: Maximum entries to return
    ///   - tree: The tree connection
    /// - Returns: Array of directory entries
    func queryDirectory(
        path: String,
        pattern: String,
        startIndex: Int,
        maxEntries: Int,
        tree: SMBTreeConnection
    ) async throws -> [SMBDirectoryEntry]

    /// Delete a file or directory
    /// - Parameters:
    ///   - path: Path relative to share root
    ///   - tree: The tree connection
    func delete(
        path: String,
        tree: SMBTreeConnection
    ) async throws

    /// Rename a file or directory
    /// - Parameters:
    ///   - oldPath: Current path
    ///   - newPath: New path
    ///   - tree: The tree connection
    func rename(
        oldPath: String,
        newPath: String,
        tree: SMBTreeConnection
    ) async throws
}

/// Simple in-memory backend for testing
public actor MemoryBackend: SMBBackend {
    private var files: [String: MemoryFile] = [:]

    private struct MemoryFile {
        var data: Data
        var isDirectory: Bool
        var createdAt: Date
        var modifiedAt: Date
    }

    public init() {
        // Create root directory
        files[""] = MemoryFile(data: Data(), isDirectory: true, createdAt: Date(), modifiedAt: Date())
    }

    public func create(
        path: String,
        disposition: SMB2CreateDisposition,
        isDirectory: Bool,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        let normalizedPath = normalizePath(path)

        switch disposition {
        case .open:
            // Must exist
            guard let file = files[normalizedPath] else {
                throw NTStatus.objectNameNotFound
            }
            return makeFileInfo(path: normalizedPath, file: file)

        case .create:
            // Must not exist
            guard files[normalizedPath] == nil else {
                throw NTStatus.objectNameCollision
            }
            let file = MemoryFile(data: Data(), isDirectory: isDirectory, createdAt: Date(), modifiedAt: Date())
            files[normalizedPath] = file
            return makeFileInfo(path: normalizedPath, file: file)

        case .openIf:
            // Create if doesn't exist
            if let file = files[normalizedPath] {
                return makeFileInfo(path: normalizedPath, file: file)
            }
            let file = MemoryFile(data: Data(), isDirectory: isDirectory, createdAt: Date(), modifiedAt: Date())
            files[normalizedPath] = file
            return makeFileInfo(path: normalizedPath, file: file)

        case .overwrite, .overwriteIf, .supersede:
            // Create or truncate
            let file = MemoryFile(data: Data(), isDirectory: isDirectory, createdAt: Date(), modifiedAt: Date())
            files[normalizedPath] = file
            return makeFileInfo(path: normalizedPath, file: file)
        }
    }

    public func read(
        path: String,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        let normalizedPath = normalizePath(path)

        guard let file = files[normalizedPath], !file.isDirectory else {
            throw NTStatus.objectNameNotFound
        }

        let startIndex = min(Int(offset), file.data.count)
        let endIndex = min(startIndex + Int(length), file.data.count)

        if startIndex >= file.data.count {
            return Data()
        }

        return file.data.subdata(in: startIndex..<endIndex)
    }

    public func write(
        path: String,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        let normalizedPath = normalizePath(path)

        guard var file = files[normalizedPath], !file.isDirectory else {
            throw NTStatus.objectNameNotFound
        }

        let startIndex = Int(offset)

        // Extend file if necessary
        if startIndex + data.count > file.data.count {
            file.data.append(Data(count: startIndex + data.count - file.data.count))
        }

        // Write data
        file.data.replaceSubrange(startIndex..<(startIndex + data.count), with: data)
        file.modifiedAt = Date()
        files[normalizedPath] = file

        return UInt32(data.count)
    }

    public func getFileInfo(
        path: String,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        let normalizedPath = normalizePath(path)

        guard let file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }

        return makeFileInfo(path: normalizedPath, file: file)
    }

    public func queryDirectory(
        path: String,
        pattern: String,
        startIndex: Int,
        maxEntries: Int,
        tree: SMBTreeConnection
    ) async throws -> [SMBDirectoryEntry] {
        let normalizedPath = normalizePath(path)
        let prefix = normalizedPath.isEmpty ? "" : normalizedPath + "/"

        var entries: [SMBDirectoryEntry] = []

        // Add . and .. for non-root directories
        if !normalizedPath.isEmpty {
            if startIndex == 0 {
                entries.append(SMBDirectoryEntry(
                    fileName: ".",
                    isDirectory: true,
                    size: 0,
                    createdAt: Date(),
                    modifiedAt: Date()
                ))
            }
            if startIndex <= 1 {
                entries.append(SMBDirectoryEntry(
                    fileName: "..",
                    isDirectory: true,
                    size: 0,
                    createdAt: Date(),
                    modifiedAt: Date()
                ))
            }
        }

        // Find children
        for (filePath, file) in files {
            guard filePath.hasPrefix(prefix) else { continue }
            let relativePath = String(filePath.dropFirst(prefix.count))
            guard !relativePath.contains("/") && !relativePath.isEmpty else { continue }

            // Check pattern match (simplified - just support *)
            if pattern != "*" && !relativePath.lowercased().contains(pattern.lowercased().replacingOccurrences(of: "*", with: "")) {
                continue
            }

            entries.append(SMBDirectoryEntry(
                fileName: relativePath,
                isDirectory: file.isDirectory,
                size: UInt64(file.data.count),
                createdAt: file.createdAt,
                modifiedAt: file.modifiedAt
            ))
        }

        // Apply pagination
        let adjustedStart = max(0, startIndex - (normalizedPath.isEmpty ? 0 : 2))
        let end = min(adjustedStart + maxEntries, entries.count)

        if adjustedStart >= entries.count {
            return []
        }

        return Array(entries[adjustedStart..<end])
    }

    public func delete(
        path: String,
        tree: SMBTreeConnection
    ) async throws {
        let normalizedPath = normalizePath(path)
        guard files[normalizedPath] != nil else {
            throw NTStatus.objectNameNotFound
        }
        files.removeValue(forKey: normalizedPath)
    }

    public func rename(
        oldPath: String,
        newPath: String,
        tree: SMBTreeConnection
    ) async throws {
        let normalizedOld = normalizePath(oldPath)
        let normalizedNew = normalizePath(newPath)

        guard let file = files[normalizedOld] else {
            throw NTStatus.objectNameNotFound
        }

        files.removeValue(forKey: normalizedOld)
        files[normalizedNew] = file
    }

    private func normalizePath(_ path: String) -> String {
        // Convert backslashes, remove leading/trailing slashes
        return path.replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func makeFileInfo(path: String, file: MemoryFile) -> SMBFileInfoResponse {
        let name = path.split(separator: "/").last.map(String.init) ?? ""
        return SMBFileInfoResponse(
            fileName: name,
            isDirectory: file.isDirectory,
            size: UInt64(file.data.count),
            createdAt: file.createdAt,
            modifiedAt: file.modifiedAt
        )
    }
}
