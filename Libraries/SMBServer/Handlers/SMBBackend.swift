// SMBBackend.swift
// SMBServer
//
// Protocol for SMB file system operations backend

import Foundation
import Utilities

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

    /// Convert FILETIME (100-nanosecond intervals since Jan 1, 1601) to Date
    /// Returns nil for special values: 0 (no change), -1/max (preserve current)
    public static func fileTimeToDate(_ filetime: UInt64) -> Date? {
        // Special values mean "don't change"
        guard filetime > 0 && filetime != 0xFFFFFFFFFFFFFFFF else { return nil }
        let seconds = Double(filetime) / 10_000_000.0 - 11644473600.0
        return Date(timeIntervalSince1970: seconds)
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

    // AAPL extension fields (used when AAPL ReadDirAttr is negotiated)
    public var resourceForkSize: UInt64
    public var finderInfo: Data
    public var unixMode: UInt16
    public var maxAccess: UInt32

    public init(
        fileName: String,
        fileId: UInt64 = 0,
        isDirectory: Bool,
        size: UInt64,
        createdAt: Date,
        modifiedAt: Date,
        accessedAt: Date? = nil,
        resourceForkSize: UInt64 = 0,
        finderInfo: Data? = nil,
        unixMode: UInt16 = 0,
        maxAccess: UInt32 = 0x001F01FF  // FILE_ALL_ACCESS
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
        self.resourceForkSize = resourceForkSize
        self.finderInfo = finderInfo ?? Data(count: 16)
        self.unixMode = unixMode
        self.maxAccess = maxAccess
    }
}

/// Protocol for SMB file system operations
public protocol SMBBackend: Sendable {
    /// List available shares
    /// - Returns: Array of share info (name and type)
    func listShares() async throws -> [SMBShareInfo]

    /// Create or open a file/directory
    /// - Parameters:
    ///   - path: SMB path (parsed with proper separator handling)
    ///   - disposition: Create disposition (open, create, etc.)
    ///   - isDirectory: Whether to create a directory
    ///   - tree: The tree connection
    /// - Returns: File info for the created/opened file
    func create(
        path: SMBPath,
        disposition: SMB2CreateDisposition,
        isDirectory: Bool,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse

    /// Read data from a file
    /// - Parameters:
    ///   - path: SMB path
    ///   - offset: Byte offset to start reading
    ///   - length: Maximum bytes to read
    ///   - tree: The tree connection
    /// - Returns: Data read from the file
    func read(
        path: SMBPath,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data

    /// Write data to a file
    /// - Parameters:
    ///   - path: SMB path
    ///   - offset: Byte offset to start writing
    ///   - data: Data to write
    ///   - tree: The tree connection
    /// - Returns: Number of bytes written
    func write(
        path: SMBPath,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32

    /// Get file information
    /// - Parameters:
    ///   - path: SMB path
    ///   - tree: The tree connection
    /// - Returns: File information
    func getFileInfo(
        path: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse

    /// Close a file (allows cleanup of cached state)
    /// - Parameters:
    ///   - path: SMB path
    ///   - tree: The tree connection
    func close(
        path: SMBPath,
        tree: SMBTreeConnection
    ) async throws

    /// Query directory contents
    /// - Parameters:
    ///   - path: Directory SMB path
    ///   - pattern: Search pattern (e.g., "*")
    ///   - startIndex: Index to start from (for continuation)
    ///   - maxEntries: Maximum entries to return
    ///   - tree: The tree connection
    /// - Returns: Array of directory entries
    func queryDirectory(
        path: SMBPath,
        pattern: String,
        startIndex: Int,
        maxEntries: Int,
        tree: SMBTreeConnection
    ) async throws -> [SMBDirectoryEntry]

    /// Delete a file or directory
    /// - Parameters:
    ///   - path: SMB path
    ///   - tree: The tree connection
    func delete(
        path: SMBPath,
        tree: SMBTreeConnection
    ) async throws

    /// Rename a file or directory
    /// - Parameters:
    ///   - oldPath: Current SMB path
    ///   - newPath: New SMB path
    ///   - tree: The tree connection
    func rename(
        oldPath: SMBPath,
        newPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws

    /// Set file info (timestamps, attributes)
    /// - Parameters:
    ///   - path: SMB path
    ///   - info: File info to set
    ///   - tree: The tree connection
    func setFileInfo(
        path: SMBPath,
        info: SMBFileInfoResponse,
        tree: SMBTreeConnection
    ) async throws

    /// Set file timestamps
    /// - Parameters:
    ///   - path: SMB path
    ///   - creationTime: New creation time (nil = don't change)
    ///   - modificationTime: New modification time (nil = don't change)
    ///   - tree: The tree connection
    func setFileTimestamps(
        path: SMBPath,
        creationTime: Date?,
        modificationTime: Date?,
        tree: SMBTreeConnection
    ) async throws

    /// Truncate or extend a file to a specific size
    /// - Parameters:
    ///   - path: SMB path
    ///   - newSize: New file size in bytes
    ///   - tree: The tree connection
    func truncateFile(
        path: SMBPath,
        newSize: UInt64,
        tree: SMBTreeConnection
    ) async throws

    // MARK: - Classic Mac Metadata Support

    /// Get an extended attribute value
    /// - Parameters:
    ///   - path: SMB path
    ///   - name: Attribute name (e.g., "com.apple.FinderInfo")
    ///   - tree: The tree connection
    /// - Returns: Attribute data, or nil if not set
    func getExtendedAttribute(
        path: SMBPath,
        name: String,
        tree: SMBTreeConnection
    ) async throws -> Data?

    /// Set an extended attribute value
    /// - Parameters:
    ///   - path: SMB path
    ///   - name: Attribute name
    ///   - value: Attribute data
    ///   - tree: The tree connection
    func setExtendedAttribute(
        path: SMBPath,
        name: String,
        value: Data,
        tree: SMBTreeConnection
    ) async throws

    /// List extended attribute names
    /// - Parameters:
    ///   - path: SMB path
    ///   - tree: The tree connection
    /// - Returns: Array of attribute names
    func listExtendedAttributes(
        path: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> [String]

    /// Read from an alternate data stream (e.g., resource fork)
    /// - Parameters:
    ///   - path: SMB path (main file, not including stream name)
    ///   - streamName: Stream name (e.g., "AFP_Resource" for resource fork)
    ///   - offset: Byte offset to start reading
    ///   - length: Maximum bytes to read
    ///   - tree: The tree connection
    /// - Returns: Stream data
    func readStream(
        path: SMBPath,
        streamName: String,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data

    /// Write to an alternate data stream
    /// - Parameters:
    ///   - path: SMB path
    ///   - streamName: Stream name
    ///   - offset: Byte offset to start writing
    ///   - data: Data to write
    ///   - tree: The tree connection
    /// - Returns: Number of bytes written
    func writeStream(
        path: SMBPath,
        streamName: String,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32

    /// Get information about alternate data streams
    /// - Parameters:
    ///   - path: SMB path
    ///   - tree: The tree connection
    /// - Returns: Array of stream info (name, size)
    func getStreamInfo(
        path: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> [(name: String, size: UInt64)]

    /// Whether this backend is read-only (defaults to false)
    var isReadOnly: Bool { get async }

    /// Truncate or extend an alternate data stream
    func truncateStream(
        path: SMBPath,
        streamName: String,
        newSize: UInt64,
        tree: SMBTreeConnection
    ) async throws

    /// Release all open backend resources (called on server shutdown)
    func closeAllResources() async
}

public extension SMBBackend {
    var isReadOnly: Bool { false }

    func truncateStream(
        path: SMBPath,
        streamName: String,
        newSize: UInt64,
        tree: SMBTreeConnection
    ) async throws {
        throw NTStatus.notSupported
    }

    func closeAllResources() async {}
}

/// Backward-compatible alias for ClassicMacMetadata
/// Prefer using ClassicMacMetadata directly for new code
public typealias ClassicMacAttribute = ClassicMacMetadata

/// Simple in-memory backend for testing
public actor MemoryBackend: SMBBackend {
    private var files: [String: MemoryFile] = [:]

    private struct MemoryFile {
        var data: Data
        var isDirectory: Bool
        var createdAt: Date
        var modifiedAt: Date
        var extendedAttributes: [String: Data]
        var streams: [String: Data]  // Alternate data streams (e.g., resource fork)

        init(data: Data = Data(), isDirectory: Bool, createdAt: Date = Date(), modifiedAt: Date = Date()) {
            self.data = data
            self.isDirectory = isDirectory
            self.createdAt = createdAt
            self.modifiedAt = modifiedAt
            self.extendedAttributes = [:]
            self.streams = [:]
        }
    }

    public init() {
        // Create root directory
        files[""] = MemoryFile(isDirectory: true)
    }

    public func listShares() async throws -> [SMBShareInfo] {
        // Return a single share named "share"
        return [SMBShareInfo(name: "share", type: .disk, remark: "Test share")]
    }

    public func create(
        path smbPath: SMBPath,
        disposition: SMB2CreateDisposition,
        isDirectory: Bool,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        let normalizedPath = smbPath.cacheKey

        // Special case: root directory always exists
        if normalizedPath.isEmpty {
            return SMBFileInfoResponse(
                fileName: "",
                isDirectory: true,
                size: 0,
                createdAt: Date(),
                modifiedAt: Date()
            )
        }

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
            let file = MemoryFile(isDirectory: isDirectory)
            files[normalizedPath] = file
            return makeFileInfo(path: normalizedPath, file: file)

        case .openIf:
            // Create if doesn't exist
            if let file = files[normalizedPath] {
                return makeFileInfo(path: normalizedPath, file: file)
            }
            let file = MemoryFile(isDirectory: isDirectory)
            files[normalizedPath] = file
            return makeFileInfo(path: normalizedPath, file: file)

        case .overwrite, .overwriteIf, .supersede:
            // Create or truncate
            let file = MemoryFile(isDirectory: isDirectory)
            files[normalizedPath] = file
            return makeFileInfo(path: normalizedPath, file: file)
        }
    }

    /// Maximum in-memory file size (64 MiB) to guard against OOM in tests/test-mode
    private static let maxInMemoryFileSize: Int = 64 * 1024 * 1024

    public func read(
        path smbPath: SMBPath,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        let normalizedPath = smbPath.cacheKey

        guard let file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }
        guard !file.isDirectory else {
            throw NTStatus.fileIsADirectory
        }

        guard offset < UInt64(file.data.count) else {
            return Data()
        }
        let startIndex = Int(offset)
        let maxReadable = file.data.count - startIndex
        let readLen = min(Int(clamping: length), maxReadable)
        return file.data.subdata(in: startIndex..<(startIndex + readLen))
    }

    public func write(
        path smbPath: SMBPath,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        let normalizedPath = smbPath.cacheKey

        guard var file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }
        guard !file.isDirectory else {
            throw NTStatus.fileIsADirectory
        }

        guard let startIndex = Int(exactly: offset),
              startIndex >= 0,
              data.count <= Self.maxInMemoryFileSize - startIndex else {
            throw NTStatus.diskFull
        }

        let endIndex = startIndex + data.count
        if endIndex > file.data.count {
            file.data.append(Data(count: endIndex - file.data.count))
        }

        file.data.replaceSubrange(startIndex..<endIndex, with: data)
        file.modifiedAt = Date()
        files[normalizedPath] = file

        return UInt32(data.count)
    }

    public func getFileInfo(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        let normalizedPath = smbPath.cacheKey

        guard let file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }

        return makeFileInfo(path: normalizedPath, file: file)
    }

    public func queryDirectory(
        path smbPath: SMBPath,
        pattern: String,
        startIndex: Int,
        maxEntries: Int,
        tree: SMBTreeConnection
    ) async throws -> [SMBDirectoryEntry] {
        let normalizedPath = smbPath.cacheKey
        let prefix = normalizedPath.isEmpty ? "" : normalizedPath + "/"

        var allEntries: [SMBDirectoryEntry] = []

        // Always add . and .. entries (SMB clients expect these)
        allEntries.append(SMBDirectoryEntry(
            fileName: ".",
            isDirectory: true,
            size: 0,
            createdAt: Date(),
            modifiedAt: Date()
        ))
        allEntries.append(SMBDirectoryEntry(
            fileName: "..",
            isDirectory: true,
            size: 0,
            createdAt: Date(),
            modifiedAt: Date()
        ))

        // Find children
        for (filePath, file) in files {
            guard filePath.hasPrefix(prefix) else { continue }
            let relativePath = String(filePath.dropFirst(prefix.count))
            guard !relativePath.contains("/") && !relativePath.isEmpty else { continue }

            // Match SMB wildcard pattern
            if pattern != "*" && !SMBPatternMatcher.matches(relativePath, pattern: pattern) {
                continue
            }

            allEntries.append(SMBDirectoryEntry(
                fileName: relativePath,
                isDirectory: file.isDirectory,
                size: UInt64(file.data.count),
                createdAt: file.createdAt,
                modifiedAt: file.modifiedAt
            ))
        }

        // Apply pagination based on startIndex
        guard startIndex >= 0, startIndex < allEntries.count, maxEntries > 0 else {
            return []
        }

        let end = min(startIndex + maxEntries, allEntries.count)
        return Array(allEntries[startIndex..<end])
    }

    public func delete(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        let normalizedPath = smbPath.cacheKey
        guard files[normalizedPath] != nil else {
            throw NTStatus.objectNameNotFound
        }
        files.removeValue(forKey: normalizedPath)
    }

    public func rename(
        oldPath: SMBPath,
        newPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        let normalizedOld = oldPath.cacheKey
        let normalizedNew = newPath.cacheKey

        guard let file = files[normalizedOld] else {
            throw NTStatus.objectNameNotFound
        }

        files.removeValue(forKey: normalizedOld)
        files[normalizedNew] = file
    }

    public func close(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        // No-op for memory backend - files are always "open"
    }

    public func setFileInfo(
        path smbPath: SMBPath,
        info: SMBFileInfoResponse,
        tree: SMBTreeConnection
    ) async throws {
        // No-op for memory backend - could update timestamps
    }

    public func setFileTimestamps(
        path smbPath: SMBPath,
        creationTime: Date?,
        modificationTime: Date?,
        tree: SMBTreeConnection
    ) async throws {
        let normalizedPath = smbPath.cacheKey

        guard var file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }

        if let creationTime = creationTime {
            file.createdAt = creationTime
        }
        if let modificationTime = modificationTime {
            file.modifiedAt = modificationTime
        }
        files[normalizedPath] = file
    }

    public func truncateFile(
        path smbPath: SMBPath,
        newSize: UInt64,
        tree: SMBTreeConnection
    ) async throws {
        let normalizedPath = smbPath.cacheKey

        guard var file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }
        guard !file.isDirectory else {
            throw NTStatus.fileIsADirectory
        }
        guard let targetSize = Int(exactly: newSize), targetSize >= 0, targetSize <= Self.maxInMemoryFileSize else {
            throw NTStatus.diskFull
        }

        let currentSize = file.data.count
        if targetSize < currentSize {
            file.data = file.data.prefix(targetSize)
        } else if targetSize > currentSize {
            file.data.append(Data(count: targetSize - currentSize))
        }

        file.modifiedAt = Date()
        files[normalizedPath] = file
    }

    public func truncateStream(
        path smbPath: SMBPath,
        streamName: String,
        newSize: UInt64,
        tree: SMBTreeConnection
    ) async throws {
        let normalizedPath = smbPath.cacheKey

        guard var file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }
        guard let targetSize = Int(exactly: newSize), targetSize >= 0, targetSize <= Self.maxInMemoryFileSize else {
            throw NTStatus.diskFull
        }

        var streamData = file.streams[streamName] ?? Data()
        if targetSize < streamData.count {
            streamData = streamData.prefix(targetSize)
        } else if targetSize > streamData.count {
            streamData.append(Data(count: targetSize - streamData.count))
        }
        file.streams[streamName] = streamData
        file.modifiedAt = Date()
        files[normalizedPath] = file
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

    // MARK: - Classic Mac Metadata Support

    public func getExtendedAttribute(
        path smbPath: SMBPath,
        name: String,
        tree: SMBTreeConnection
    ) async throws -> Data? {
        let normalizedPath = smbPath.cacheKey

        guard let file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }

        return file.extendedAttributes[name]
    }

    public func setExtendedAttribute(
        path smbPath: SMBPath,
        name: String,
        value: Data,
        tree: SMBTreeConnection
    ) async throws {
        let normalizedPath = smbPath.cacheKey

        guard var file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }

        file.extendedAttributes[name] = value
        file.modifiedAt = Date()
        files[normalizedPath] = file
    }

    public func listExtendedAttributes(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> [String] {
        let normalizedPath = smbPath.cacheKey

        guard let file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }

        return Array(file.extendedAttributes.keys)
    }

    public func readStream(
        path smbPath: SMBPath,
        streamName: String,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        let normalizedPath = smbPath.cacheKey

        guard let file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }

        guard let streamData = file.streams[streamName] else {
            throw NTStatus.objectNameNotFound
        }

        guard offset < UInt64(streamData.count) else {
            return Data()
        }
        let startIndex = Int(offset)
        let readLen = min(Int(clamping: length), streamData.count - startIndex)
        return streamData.subdata(in: startIndex..<(startIndex + readLen))
    }

    public func writeStream(
        path smbPath: SMBPath,
        streamName: String,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        let normalizedPath = smbPath.cacheKey

        guard var file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }
        guard let startIndex = Int(exactly: offset),
              startIndex >= 0,
              data.count <= Self.maxInMemoryFileSize - startIndex else {
            throw NTStatus.diskFull
        }

        var streamData = file.streams[streamName] ?? Data()
        let endIndex = startIndex + data.count

        if endIndex > streamData.count {
            streamData.append(Data(count: endIndex - streamData.count))
        }

        streamData.replaceSubrange(startIndex..<endIndex, with: data)
        file.streams[streamName] = streamData
        file.modifiedAt = Date()
        files[normalizedPath] = file

        return UInt32(data.count)
    }

    public func getStreamInfo(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> [(name: String, size: UInt64)] {
        let normalizedPath = smbPath.cacheKey

        guard let file = files[normalizedPath] else {
            throw NTStatus.objectNameNotFound
        }

        var streams: [(name: String, size: UInt64)] = []

        // Always include the main data stream
        streams.append((name: "::$DATA", size: UInt64(file.data.count)))

        // Add any alternate streams
        for (name, data) in file.streams {
            streams.append((name: ":\(name):$DATA", size: UInt64(data.count)))
        }

        return streams
    }

    // MARK: - Helper Methods for Classic Mac Metadata

    /// Set Finder Info (type/creator codes and flags)
    /// This is a convenience method that wraps setExtendedAttribute
    public func setFinderInfo(
        path: String,
        typeCode: UInt32,
        creatorCode: UInt32,
        finderFlags: UInt16 = 0,
        tree: SMBTreeConnection
    ) async throws {
        var finderInfo = Data(count: 32)

        // Type code (bytes 0-3, big-endian)
        finderInfo[0] = UInt8((typeCode >> 24) & 0xFF)
        finderInfo[1] = UInt8((typeCode >> 16) & 0xFF)
        finderInfo[2] = UInt8((typeCode >> 8) & 0xFF)
        finderInfo[3] = UInt8(typeCode & 0xFF)

        // Creator code (bytes 4-7, big-endian)
        finderInfo[4] = UInt8((creatorCode >> 24) & 0xFF)
        finderInfo[5] = UInt8((creatorCode >> 16) & 0xFF)
        finderInfo[6] = UInt8((creatorCode >> 8) & 0xFF)
        finderInfo[7] = UInt8(creatorCode & 0xFF)

        // Finder flags (bytes 8-9, big-endian)
        finderInfo[8] = UInt8((finderFlags >> 8) & 0xFF)
        finderInfo[9] = UInt8(finderFlags & 0xFF)

        // Remaining bytes are zero (location, folder, extended info)

        try await setExtendedAttribute(
            path: SMBPath(path),
            name: ClassicMacAttribute.finderInfo,
            value: finderInfo,
            tree: tree
        )
    }

    /// Get Finder Info (type/creator codes)
    /// This is a convenience method that wraps getExtendedAttribute
    public func getFinderInfo(
        path: String,
        tree: SMBTreeConnection
    ) async throws -> (typeCode: UInt32, creatorCode: UInt32, flags: UInt16)? {
        guard let finderInfo = try await getExtendedAttribute(
            path: SMBPath(path),
            name: ClassicMacAttribute.finderInfo,
            tree: tree
        ), finderInfo.count >= 10 else {
            return nil
        }

        let byte0 = UInt32(finderInfo[0])
        let byte1 = UInt32(finderInfo[1])
        let byte2 = UInt32(finderInfo[2])
        let byte3 = UInt32(finderInfo[3])
        let typeCode = (byte0 << 24) | (byte1 << 16) | (byte2 << 8) | byte3

        let byte4 = UInt32(finderInfo[4])
        let byte5 = UInt32(finderInfo[5])
        let byte6 = UInt32(finderInfo[6])
        let byte7 = UInt32(finderInfo[7])
        let creatorCode = (byte4 << 24) | (byte5 << 16) | (byte6 << 8) | byte7

        let flags = UInt16(finderInfo[8]) << 8 | UInt16(finderInfo[9])

        return (typeCode, creatorCode, flags)
    }
}
