// CLIState.swift
// RetroMountCLI
//
// Session state management for AFP CLI client

import Foundation
import AFPProtocol
import Utilities

/// Manages the state of an AFP CLI session
final class CLIState: @unchecked Sendable {
    private let client: AFPClient
    private var volumeID: UInt16?
    private var volumeName: String = ""
    private var currentDirectoryID: UInt32 = 2  // Root directory
    private var pathComponents: [String] = []

    // Cache for tab completion
    private var cachedContents: [AFPFileInfo] = []
    private var cacheDirectoryID: UInt32 = 0

    init(host: String, port: UInt16) {
        self.client = AFPClient(host: host, port: port)
    }

    var serverName: String {
        get async { await client.serverName }
    }

    var currentPath: String {
        if pathComponents.isEmpty {
            return "/\(volumeName)"
        }
        return "/\(volumeName)/\(pathComponents.joined(separator: "/"))"
    }

    // MARK: - Connection

    func connect() async throws {
        try await client.connect()
    }

    func disconnect() async {
        await client.disconnect()
    }

    func loginGuest() async throws {
        try await client.loginGuest()
    }

    func login(username: String, password: String) async throws {
        try await client.login(username: username, password: password)
    }

    // MARK: - Volumes

    func getVolumes() async throws -> [(name: String, hasPassword: Bool)] {
        try await client.getVolumes()
    }

    func openVolume(_ name: String, password: String? = nil) async throws {
        let id = try await client.openVolume(name: name, password: password)
        volumeID = id
        volumeName = name
        currentDirectoryID = 2  // Root
        pathComponents = []
    }

    // MARK: - Navigation

    func changeDirectory(_ path: String) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        if path == "/" {
            // Go to volume root
            currentDirectoryID = 2
            pathComponents = []
            return
        }

        if path == ".." {
            // Go up one level
            if pathComponents.isEmpty {
                return  // Already at root
            }

            // Get parent directory
            pathComponents.removeLast()
            if pathComponents.isEmpty {
                currentDirectoryID = 2
            } else {
                // Need to navigate to parent
                let parentPath = pathComponents.joined(separator: "/")
                let info = try await client.getFileDirParams(
                    volumeID: volID,
                    directoryID: 2,
                    path: parentPath
                )
                currentDirectoryID = info.nodeID
            }
            return
        }

        // Resolve the path
        let targetPath: String
        let newComponents: [String]

        if path.hasPrefix("/") {
            // Absolute path (relative to volume root)
            let cleanPath = String(path.dropFirst())
            newComponents = cleanPath.split(separator: "/").map(String.init)
            targetPath = cleanPath
        } else {
            // Relative path
            newComponents = pathComponents + path.split(separator: "/").map(String.init)
            targetPath = newComponents.joined(separator: "/")
        }

        // Verify the directory exists
        let info = try await client.getFileDirParams(
            volumeID: volID,
            directoryID: 2,
            path: targetPath
        )

        guard info.isDirectory else {
            throw CLIError.notADirectory(path)
        }

        currentDirectoryID = info.nodeID
        pathComponents = newComponents
    }

    // MARK: - Directory Listing

    func listDirectory(path: String? = nil) async throws -> [AFPFileInfo] {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        let dirID: UInt32
        if let path = path {
            let info = try await client.getFileDirParams(
                volumeID: volID,
                directoryID: currentDirectoryID,
                path: path
            )
            guard info.isDirectory else {
                throw CLIError.notADirectory(path)
            }
            dirID = info.nodeID
        } else {
            dirID = currentDirectoryID
        }

        let contents = try await client.enumerate(
            volumeID: volID,
            directoryID: dirID
        )

        // Update cache
        if path == nil {
            cachedContents = contents
            cacheDirectoryID = dirID
        }

        return contents
    }

    // MARK: - File Info

    func getFileInfo(_ path: String) async throws -> AFPFileInfo {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        return try await client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path
        )
    }

    // MARK: - File Transfer

    func downloadFile(_ remotePath: String) async throws -> (data: Data, finderInfo: FinderInfo?) {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Get file info (including FinderInfo)
        let fileInfo = try await client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath
        )

        guard !fileInfo.isDirectory else {
            throw CLIError.isADirectory(remotePath)
        }

        // Open the data fork
        let forkRef = try await client.openFork(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remotePath,
            resourceFork: false,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        // Read the entire file
        let fileSize = Int32(fileInfo.dataForkLength)
        var data = Data()
        var offset: Int32 = 0
        let chunkSize: Int32 = 65536  // 64KB chunks

        while offset < fileSize {
            let toRead = min(chunkSize, fileSize - offset)
            let chunk = try await client.read(
                forkRefNum: forkRef,
                offset: offset,
                length: toRead
            )
            data.append(chunk)
            offset += Int32(chunk.count)

            if chunk.isEmpty { break }
        }

        return (data: data, finderInfo: fileInfo.finderInfo)
    }

    func uploadFile(_ localPath: String, remoteName: String, data: Data, finderInfo: FinderInfo?) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Create the file
        try await client.createFile(
            volumeID: volID,
            directoryID: currentDirectoryID,
            name: remoteName
        )

        // Open the data fork for writing
        let forkRef = try await client.openFork(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: remoteName,
            resourceFork: false,
            accessMode: .write
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        // Write data in chunks
        var offset: Int32 = 0
        let chunkSize = 65536  // 64KB chunks

        while offset < Int32(data.count) {
            let end = min(Int(offset) + chunkSize, data.count)
            let chunk = data.subdata(in: Int(offset)..<end)

            _ = try await client.write(
                forkRefNum: forkRef,
                offset: offset,
                data: chunk
            )

            offset += Int32(chunk.count)
        }

        // Flush
        try await client.flushFork(forkRef)

        // Set FinderInfo if available
        if let info = finderInfo {
            try await client.setFileDirParams(
                volumeID: volID,
                directoryID: currentDirectoryID,
                path: remoteName,
                finderInfo: info
            )
        }
    }

    // MARK: - Tab Completion

    func completeRemotePath(_ partial: String, directoriesOnly: Bool) -> [String] {
        // Use cached contents if available and in current directory
        guard cacheDirectoryID == currentDirectoryID else {
            return []
        }

        let items = cachedContents.filter { item in
            let nameMatches = item.name.lowercased().hasPrefix(partial.lowercased())
            if directoriesOnly {
                return nameMatches && item.isDirectory
            }
            return nameMatches
        }

        return items.map { item in
            item.isDirectory ? item.name + "/" : item.name
        }
    }
}

// MARK: - Errors

enum CLIError: Error, LocalizedError {
    case noVolumeOpen
    case notADirectory(String)
    case isADirectory(String)
    case fileNotFound(String)

    var errorDescription: String? {
        switch self {
        case .noVolumeOpen:
            return "No volume is open"
        case .notADirectory(let path):
            return "Not a directory: \(path)"
        case .isADirectory(let path):
            return "Is a directory: \(path)"
        case .fileNotFound(let path):
            return "File not found: \(path)"
        }
    }
}
