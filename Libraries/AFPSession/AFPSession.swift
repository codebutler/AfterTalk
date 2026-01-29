// AFPSession.swift
// AFPSession
//
// High-level AFP session management for client applications.
// Provides a clean API for connecting to AFP servers and managing files.

import Foundation
import AFPProtocol
import AppleTalkCore
import Shared
import Utilities
import Logging

/// High-level AFP session for client applications
public actor AFPSession {
    private let logger = Logger(label: "com.codebutler.afpertalk.session")

    public let config: AFPSessionConfig
    private let client: AFPClient

    // Session state
    private var _isConnected = false
    private var _isLoggedIn = false
    private var openVolumes: [String: OpenVolume] = [:]
    private var currentVolumeName: String?
    private var currentPath: [String] = []
    private var currentDirectoryID: UInt32 = 2  // Root

    public init(config: AFPSessionConfig, transport: AFPTransport) {
        self.config = config
        self.client = AFPClient(transport: transport)
    }

    // MARK: - Connection Lifecycle

    /// Connect to the AFP server
    public func connect() async throws {
        guard !_isConnected else { return }

        try await client.connect()
        _isConnected = true

        logger.info("Connected to server")

        // Login if credentials provided
        if let username = config.username, let password = config.password {
            try await client.login(username: username, password: password)
            _isLoggedIn = true
            logger.info("Logged in as \(username)")
        } else {
            try await client.loginGuest()
            _isLoggedIn = true
            logger.info("Logged in as guest")
        }

        // Open initial volume if specified
        if let volumeName = config.initialVolume {
            try await openVolume(volumeName)
        }
    }

    /// Disconnect from the server
    public func disconnect() async {
        // Close all volumes
        for volumeName in openVolumes.keys {
            try? await closeVolume(volumeName)
        }

        await client.disconnect()
        _isConnected = false
        _isLoggedIn = false
        logger.info("Disconnected")
    }

    /// Whether the session is connected
    public var isConnected: Bool {
        _isConnected
    }

    /// Whether the session is logged in
    public var isLoggedIn: Bool {
        _isLoggedIn
    }

    /// The server name
    public var serverName: String {
        get async { await client.serverName }
    }

    // MARK: - Volume Operations

    /// List available volumes
    public func listVolumes() async throws -> [VolumeListEntry] {
        guard _isLoggedIn else {
            throw AFPSessionError.notLoggedIn
        }

        let volumes = try await client.getVolumes()
        return volumes.map { VolumeListEntry(name: $0.name, hasPassword: $0.hasPassword) }
    }

    /// Open a volume
    public func openVolume(_ name: String, password: String? = nil) async throws {
        guard _isLoggedIn else {
            throw AFPSessionError.notLoggedIn
        }

        let volumeID = try await client.openVolume(name: name, password: password)
        openVolumes[name] = OpenVolume(name: name, volumeID: volumeID)
        currentVolumeName = name
        currentPath = []
        currentDirectoryID = 2

        logger.info("Opened volume '\(name)' (ID: \(volumeID))")
    }

    /// Close a volume
    public func closeVolume(_ name: String) async throws {
        guard let volume = openVolumes[name] else {
            throw AFPSessionError.volumeNotOpen(name)
        }

        try await client.closeVolume(volume.volumeID)
        openVolumes.removeValue(forKey: name)

        if currentVolumeName == name {
            currentVolumeName = nil
            currentPath = []
            currentDirectoryID = 2
        }

        logger.info("Closed volume '\(name)'")
    }

    /// Get volume statistics
    public func getVolumeStats(_ name: String? = nil) async throws -> AFPVolumeInfo {
        let volumeName = name ?? currentVolumeName
        guard let vn = volumeName, let volume = openVolumes[vn] else {
            throw AFPSessionError.noVolumeOpen
        }

        return try await client.getVolumeParams(volume.volumeID)
    }

    /// The currently active volume name
    public var currentVolume: String? {
        currentVolumeName
    }

    // MARK: - Navigation

    /// Get the current working path
    public func getCurrentPath() -> String {
        guard let volumeName = currentVolumeName else {
            return "/"
        }
        if currentPath.isEmpty {
            return "/\(volumeName)"
        }
        return "/\(volumeName)/\(currentPath.joined(separator: "/"))"
    }

    /// Change to a directory
    public func changeDirectory(_ path: String) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        // Handle root
        if path == "/" || path.isEmpty {
            currentPath = []
            currentDirectoryID = 2
            return
        }

        // Parse path
        let components = parsePath(path)

        // Navigate
        var dirID: UInt32 = path.hasPrefix("/") ? 2 : currentDirectoryID
        var newPath = path.hasPrefix("/") ? [] : currentPath

        for component in components {
            if component == ".." {
                if !newPath.isEmpty {
                    newPath.removeLast()
                    // Re-navigate from root to find parent dirID
                    dirID = 2
                    for p in newPath {
                        let info = try await client.getFileDirParams(
                            volumeID: volume.volumeID,
                            directoryID: dirID,
                            path: p
                        )
                        dirID = info.nodeID
                    }
                }
            } else if component != "." {
                let info = try await client.getFileDirParams(
                    volumeID: volume.volumeID,
                    directoryID: dirID,
                    path: component
                )

                guard info.isDirectory else {
                    throw AFPSessionError.notADirectory(component)
                }

                dirID = info.nodeID
                newPath.append(component)
            }
        }

        currentPath = newPath
        currentDirectoryID = dirID
    }

    /// List contents of the current directory or specified path
    public func listDirectory(_ path: String? = nil) async throws -> [AFPFileInfo] {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        var dirID = currentDirectoryID

        if let p = path, !p.isEmpty {
            let info = try await client.getFileDirParams(
                volumeID: volume.volumeID,
                directoryID: currentDirectoryID,
                path: p
            )
            if info.isDirectory {
                dirID = info.nodeID
            } else {
                // Single file - return just that file's info
                return [info]
            }
        }

        return try await client.enumerate(volumeID: volume.volumeID, directoryID: dirID)
    }

    // MARK: - File Information

    /// Get info about a file or directory
    public func getFileInfo(_ path: String) async throws -> AFPFileInfo {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        return try await client.getFileDirParams(
            volumeID: volume.volumeID,
            directoryID: currentDirectoryID,
            path: path
        )
    }

    // MARK: - File Transfer

    /// Download a file
    public func download(
        _ remotePath: String,
        progress: ProgressHandler? = nil
    ) async throws -> DownloadedFile {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        // Get file info
        let fileInfo = try await client.getFileDirParams(
            volumeID: volume.volumeID,
            directoryID: currentDirectoryID,
            path: remotePath
        )

        guard !fileInfo.isDirectory else {
            throw AFPSessionError.isADirectory(remotePath)
        }

        let totalSize = fileInfo.dataForkLength + fileInfo.resourceForkLength

        // Download data fork
        var dataFork = Data()
        if fileInfo.dataForkLength > 0 {
            dataFork = try await downloadFork(
                volumeID: volume.volumeID,
                path: remotePath,
                resourceFork: false,
                size: fileInfo.dataForkLength,
                totalSize: totalSize,
                baseProgress: 0,
                progress: progress
            )
        }

        // Download resource fork
        var resourceFork = Data()
        if fileInfo.resourceForkLength > 0 {
            resourceFork = try await downloadFork(
                volumeID: volume.volumeID,
                path: remotePath,
                resourceFork: true,
                size: fileInfo.resourceForkLength,
                totalSize: totalSize,
                baseProgress: fileInfo.dataForkLength,
                progress: progress
            )
        }

        progress?.complete()

        return DownloadedFile(
            name: fileInfo.name,
            dataFork: dataFork,
            resourceFork: resourceFork,
            finderInfo: fileInfo.finderInfo
        )
    }

    /// Upload a file
    public func upload(
        _ localData: Data,
        resourceFork: Data = Data(),
        finderInfo: FinderInfo? = nil,
        to remotePath: String,
        progress: ProgressHandler? = nil
    ) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        let totalSize = Int64(localData.count + resourceFork.count)

        // Create file
        try await client.createFile(
            volumeID: volume.volumeID,
            directoryID: currentDirectoryID,
            name: remotePath
        )

        // Upload data fork
        if !localData.isEmpty {
            try await uploadFork(
                volumeID: volume.volumeID,
                path: remotePath,
                resourceFork: false,
                data: localData,
                totalSize: totalSize,
                baseProgress: 0,
                progress: progress
            )
        }

        // Upload resource fork
        if !resourceFork.isEmpty {
            try await uploadFork(
                volumeID: volume.volumeID,
                path: remotePath,
                resourceFork: true,
                data: resourceFork,
                totalSize: totalSize,
                baseProgress: Int64(localData.count),
                progress: progress
            )
        }

        // Set FinderInfo
        if let info = finderInfo {
            try await client.setFileDirParams(
                volumeID: volume.volumeID,
                directoryID: currentDirectoryID,
                path: remotePath,
                finderInfo: info
            )
        }

        progress?.complete()
    }

    // MARK: - File Operations

    /// Delete a file or directory
    public func delete(_ path: String) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        try await client.delete(
            volumeID: volume.volumeID,
            directoryID: currentDirectoryID,
            path: path
        )
    }

    /// Create a directory
    public func createDirectory(_ path: String) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        _ = try await client.createDirectory(
            volumeID: volume.volumeID,
            directoryID: currentDirectoryID,
            name: path
        )
    }

    /// Rename a file or directory
    public func rename(from oldPath: String, to newName: String) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        try await client.rename(
            volumeID: volume.volumeID,
            directoryID: currentDirectoryID,
            oldPath: oldPath,
            newName: newName
        )
    }

    /// Set file type and creator codes
    public func setTypeCreator(_ path: String, type: String, creator: String) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        var info = FinderInfo()
        info.fileType = FourCharCode(type)
        info.creator = FourCharCode(creator)

        try await client.setFileDirParams(
            volumeID: volume.volumeID,
            directoryID: currentDirectoryID,
            path: path,
            finderInfo: info
        )
    }

    // MARK: - Private Helpers

    private func parsePath(_ path: String) -> [String] {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
    }

    private func downloadFork(
        volumeID: UInt16,
        path: String,
        resourceFork: Bool,
        size: Int64,
        totalSize: Int64,
        baseProgress: Int64,
        progress: ProgressHandler?
    ) async throws -> Data {
        guard size > 0 else { return Data() }

        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .readOnly
        )

        defer {
            Task { try? await client.closeFork(forkRef) }
        }

        var data = Data()
        var offset: Int32 = 0
        let chunkSize: Int32 = 65536

        while offset < Int32(size) {
            let toRead = min(chunkSize, Int32(size) - offset)
            let chunk = try await client.read(
                forkRefNum: forkRef,
                offset: offset,
                length: toRead
            )
            data.append(chunk)
            offset += Int32(chunk.count)

            progress?.update(
                bytesTransferred: baseProgress + Int64(offset),
                totalBytes: totalSize
            )

            if chunk.isEmpty { break }
        }

        return data
    }

    private func uploadFork(
        volumeID: UInt16,
        path: String,
        resourceFork: Bool,
        data: Data,
        totalSize: Int64,
        baseProgress: Int64,
        progress: ProgressHandler?
    ) async throws {
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .write
        )

        defer {
            Task { try? await client.closeFork(forkRef) }
        }

        var offset: Int32 = 0
        let chunkSize = AFPConstants.writeChunkSize

        while offset < Int32(data.count) {
            let end = min(Int(offset) + chunkSize, data.count)
            let chunk = data.subdata(in: Int(offset)..<end)

            _ = try await client.write(
                forkRefNum: forkRef,
                offset: offset,
                data: chunk
            )

            offset += Int32(chunk.count)
            progress?.update(
                bytesTransferred: baseProgress + Int64(offset),
                totalBytes: totalSize
            )
        }

        try await client.flushFork(forkRef)
    }
}

// MARK: - Supporting Types

/// Configuration for an AFP session
public struct AFPSessionConfig: Sendable {
    public let transport: NetworkTransport
    public let username: String?
    public let password: String?
    public let initialVolume: String?
    public let readOnly: Bool

    public init(
        transport: NetworkTransport,
        username: String? = nil,
        password: String? = nil,
        initialVolume: String? = nil,
        readOnly: Bool = false
    ) {
        self.transport = transport
        self.username = username
        self.password = password
        self.initialVolume = initialVolume
        self.readOnly = readOnly
    }
}

/// Volume list entry
public struct VolumeListEntry: Sendable {
    public let name: String
    public let hasPassword: Bool
}

/// Open volume tracking
struct OpenVolume {
    let name: String
    let volumeID: UInt16
}

/// Downloaded file data
public struct DownloadedFile: Sendable {
    public let name: String
    public let dataFork: Data
    public let resourceFork: Data
    public let finderInfo: FinderInfo?
}

/// Progress reporting protocol
public protocol ProgressHandler: Sendable {
    func update(bytesTransferred: Int64, totalBytes: Int64?)
    func complete()
    func failed(_ error: Error)
}

/// AFP session errors
public enum AFPSessionError: Error, LocalizedError {
    case notConnected
    case notLoggedIn
    case noVolumeOpen
    case volumeNotOpen(String)
    case notADirectory(String)
    case isADirectory(String)
    case fileNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to server"
        case .notLoggedIn:
            return "Not logged in"
        case .noVolumeOpen:
            return "No volume is open"
        case .volumeNotOpen(let name):
            return "Volume '\(name)' is not open"
        case .notADirectory(let path):
            return "Not a directory: \(path)"
        case .isADirectory(let path):
            return "Is a directory: \(path)"
        case .fileNotFound(let path):
            return "File not found: \(path)"
        }
    }
}
