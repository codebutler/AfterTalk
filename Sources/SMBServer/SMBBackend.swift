// SMBBackend.swift
// SMBServer
//
// Protocol for SMB storage backends

import Foundation

/// Protocol for SMB storage backends
/// Backends implement this protocol to provide storage for SMB clients
public protocol SMBBackend: Sendable {
    // MARK: - Authentication

    /// Authenticate a user
    /// - Parameters:
    ///   - username: The username
    ///   - password: The password
    /// - Returns: True if authentication succeeded
    func authenticate(username: String, password: String) async throws -> Bool

    // MARK: - Share Operations

    /// List available shares
    /// - Returns: Array of share information
    func listShares() async throws -> [SMBShareInfo]

    /// Connect to a share
    /// - Parameter name: Share name
    /// - Returns: Tree ID for subsequent operations
    func connectShare(name: String) async throws -> UInt32

    /// Disconnect from a share
    /// - Parameter treeID: The tree ID from connectShare
    func disconnectShare(treeID: UInt32) async throws

    // MARK: - File/Directory Operations

    /// Create or open a file/directory
    /// - Parameters:
    ///   - treeID: Tree ID of the share
    ///   - path: Path relative to share root
    ///   - accessMask: Requested access rights
    ///   - attributes: File attributes for creation
    ///   - shareAccess: Share access mode
    ///   - disposition: Create disposition
    ///   - options: Create options
    /// - Returns: Create result with handle and file info
    func create(
        treeID: UInt32,
        path: String,
        accessMask: SMBAccessMask,
        attributes: SMBFileAttributes,
        shareAccess: SMBAccessMask,
        disposition: SMBCreateDisposition,
        options: SMBCreateOptions
    ) async throws -> SMBCreateResult

    /// Close a file handle
    /// - Parameter handle: The file handle to close
    func close(handle: SMBFileHandle) async throws

    /// Read data from a file
    /// - Parameters:
    ///   - handle: File handle
    ///   - offset: Offset to read from
    ///   - length: Number of bytes to read
    /// - Returns: Data read from file
    func read(handle: SMBFileHandle, offset: UInt64, length: UInt32) async throws -> Data

    /// Write data to a file
    /// - Parameters:
    ///   - handle: File handle
    ///   - offset: Offset to write at
    ///   - data: Data to write
    /// - Returns: Number of bytes written
    func write(handle: SMBFileHandle, offset: UInt64, data: Data) async throws -> UInt32

    /// Flush file data to disk
    /// - Parameter handle: File handle
    func flush(handle: SMBFileHandle) async throws

    /// Delete a file or directory
    /// - Parameters:
    ///   - treeID: Tree ID of the share
    ///   - path: Path to delete
    func delete(treeID: UInt32, path: String) async throws

    /// Rename/move a file or directory
    /// - Parameters:
    ///   - treeID: Tree ID of the share
    ///   - oldPath: Current path
    ///   - newPath: New path
    ///   - replaceIfExists: Whether to replace existing file
    func rename(treeID: UInt32, oldPath: String, newPath: String, replaceIfExists: Bool) async throws

    // MARK: - Directory Enumeration

    /// Query directory contents
    /// - Parameters:
    ///   - handle: Directory handle
    ///   - pattern: Search pattern (e.g., "*")
    ///   - infoClass: Directory information class
    ///   - flags: Query flags
    /// - Returns: Array of file information
    func queryDirectory(
        handle: SMBFileHandle,
        pattern: String,
        infoClass: SMBDirectoryInfoClass,
        flags: UInt8
    ) async throws -> [SMBFileInfo]

    // MARK: - File Information

    /// Query file information
    /// - Parameters:
    ///   - handle: File handle
    ///   - infoClass: Information class to query
    /// - Returns: File information
    func queryInfo(handle: SMBFileHandle, infoClass: SMBFileInfoClass) async throws -> SMBFileInfo

    /// Set file information
    /// - Parameters:
    ///   - handle: File handle
    ///   - infoClass: Information class to set
    ///   - info: Information to set
    func setInfo(handle: SMBFileHandle, infoClass: SMBFileInfoClass, info: SMBFileInfo) async throws

    // MARK: - Filesystem Information

    /// Query filesystem information
    /// - Parameters:
    ///   - treeID: Tree ID of the share
    ///   - infoClass: Filesystem information class
    /// - Returns: Filesystem information (type varies by class)
    func queryFilesystemInfo(treeID: UInt32, infoClass: SMBFilesystemInfoClass) async throws -> Any

    // MARK: - Extended Attributes / Named Streams (Optional)

    /// Read a named stream (e.g., resource fork as :AFP_Resource)
    /// - Parameters:
    ///   - handle: File handle
    ///   - streamName: Name of the stream
    ///   - offset: Offset to read from
    ///   - length: Number of bytes to read
    /// - Returns: Stream data, or nil if stream doesn't exist
    func readStream(handle: SMBFileHandle, streamName: String, offset: UInt64, length: UInt32) async throws -> Data?

    /// Write to a named stream
    /// - Parameters:
    ///   - handle: File handle
    ///   - streamName: Name of the stream
    ///   - offset: Offset to write at
    ///   - data: Data to write
    /// - Returns: Number of bytes written
    func writeStream(handle: SMBFileHandle, streamName: String, offset: UInt64, data: Data) async throws -> UInt32

    /// List named streams for a file
    /// - Parameter handle: File handle
    /// - Returns: Array of stream information
    func listStreams(handle: SMBFileHandle) async throws -> [SMBStreamInfo]
}

/// Information about a named stream
public struct SMBStreamInfo: Sendable {
    public let name: String
    public let size: UInt64
    public let allocationSize: UInt64

    public init(name: String, size: UInt64, allocationSize: UInt64? = nil) {
        self.name = name
        self.size = size
        self.allocationSize = allocationSize ?? ((size + 4095) / 4096 * 4096)
    }
}

// MARK: - Default Implementations

public extension SMBBackend {
    /// Default implementation for streams - returns nil/empty
    func readStream(handle: SMBFileHandle, streamName: String, offset: UInt64, length: UInt32) async throws -> Data? {
        return nil
    }

    func writeStream(handle: SMBFileHandle, streamName: String, offset: UInt64, data: Data) async throws -> UInt32 {
        throw SMBError.unsupportedOperation("Named streams not supported")
    }

    func listStreams(handle: SMBFileHandle) async throws -> [SMBStreamInfo] {
        // Default: return just the data stream
        return [SMBStreamInfo(name: "::$DATA", size: 0)]
    }
}
