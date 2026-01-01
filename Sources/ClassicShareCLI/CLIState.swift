// CLIState.swift
// ClassicShareCLI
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

    init(appleTalkInterface: String, serverSLS: AppleTalkAddress, localNode: UInt8) {
        self.client = AFPClient(appleTalkInterface: appleTalkInterface, serverSLS: serverSLS, localNode: localNode)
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

            pathComponents.removeLast()

            if pathComponents.isEmpty {
                // Going back to volume root
                currentDirectoryID = 2
            } else {
                // Navigate from root to get parent directory ID
                var dirID: UInt32 = 2
                for component in pathComponents {
                    let info = try await client.getFileDirParams(
                        volumeID: volID,
                        directoryID: dirID,
                        path: component
                    )
                    dirID = info.nodeID
                }
                currentDirectoryID = dirID
            }
            return
        }

        // Split path into components
        let components: [String]
        var startDirID: UInt32
        var startComponents: [String]

        if path.hasPrefix("/") {
            // Absolute path (relative to volume root)
            components = path.dropFirst().split(separator: "/").map(String.init)
            startDirID = 2
            startComponents = []
        } else {
            // Relative path
            components = path.split(separator: "/").map(String.init)
            startDirID = currentDirectoryID
            startComponents = pathComponents
        }

        // Navigate one component at a time
        var dirID = startDirID
        var builtComponents = startComponents

        for component in components {
            let info = try await client.getFileDirParams(
                volumeID: volID,
                directoryID: dirID,
                path: component
            )

            guard info.isDirectory else {
                throw CLIError.notADirectory(component)
            }

            dirID = info.nodeID
            builtComponents.append(component)
        }

        currentDirectoryID = dirID
        pathComponents = builtComponents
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

    func deleteFile(_ path: String) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        try await client.delete(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path
        )
    }

    func createDirectory(_ name: String) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        _ = try await client.createDirectory(
            volumeID: volID,
            directoryID: currentDirectoryID,
            name: name
        )
    }

    func renameFile(_ oldName: String, to newName: String) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        try await client.rename(
            volumeID: volID,
            directoryID: currentDirectoryID,
            oldPath: oldName,
            newName: newName
        )
    }

    func setFileType(_ path: String, type: String, creator: String) async throws {
        guard let volID = volumeID else {
            throw CLIError.noVolumeOpen
        }

        var info = FinderInfo()
        info.fileType = FourCharCode(type)
        info.creator = FourCharCode(creator)

        try await client.setFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path,
            finderInfo: info
        )
    }

    // MARK: - Tab Completion

    func completeRemotePath(_ partial: String, directoriesOnly: Bool) -> [String] {
        // Strip leading quote if present
        var isQuoted = false
        var cleanPartial = partial
        if cleanPartial.hasPrefix("\"") {
            isQuoted = true
            cleanPartial = String(cleanPartial.dropFirst())
        }

        // Split into directory path and name prefix
        let components = cleanPartial.split(separator: "/", omittingEmptySubsequences: false).map(String.init)

        if components.count <= 1 {
            // No subdirectory - complete in current directory
            return completeInDirectory(
                currentDirectoryID,
                prefix: cleanPartial,
                directoriesOnly: directoriesOnly,
                pathPrefix: "",
                isQuoted: isQuoted
            )
        }

        // Has subdirectory prefix - resolve and complete inside it
        let dirComponents = Array(components.dropLast())
        let namePrefix = components.last ?? ""
        let pathPrefix = dirComponents.joined(separator: "/") + "/"

        // Resolve the subdirectory path
        guard let targetDirID = resolveDirectorySync(dirComponents) else {
            return []
        }

        return completeInDirectory(
            targetDirID,
            prefix: namePrefix,
            directoriesOnly: directoriesOnly,
            pathPrefix: pathPrefix,
            isQuoted: isQuoted
        )
    }

    private func completeInDirectory(
        _ dirID: UInt32,
        prefix: String,
        directoriesOnly: Bool,
        pathPrefix: String,
        isQuoted: Bool
    ) -> [String] {
        // Fetch directory contents
        let contents = fetchDirectorySync(dirID)

        let items = contents.filter { item in
            let nameMatches = item.name.lowercased().hasPrefix(prefix.lowercased())
            if directoriesOnly {
                return nameMatches && item.isDirectory
            }
            return nameMatches
        }

        return items.map { item in
            let name = item.isDirectory ? item.name + "/" : item.name
            let fullPath = pathPrefix + name

            // Quote if path contains space or was already quoted
            if fullPath.contains(" ") || isQuoted {
                return "\"" + fullPath + "\""
            }
            return fullPath
        }
    }

    /// Resolve a path of directory components to a directory ID
    private func resolveDirectorySync(_ components: [String]) -> UInt32? {
        guard let volID = volumeID else { return nil }

        var dirID = currentDirectoryID

        for component in components {
            guard let info = getFileDirParamsSync(volumeID: volID, dirID: dirID, name: component) else {
                return nil
            }
            guard info.isDirectory else {
                return nil
            }
            dirID = info.nodeID
        }

        return dirID
    }

    /// Synchronously fetch directory contents
    private func fetchDirectorySync(_ dirID: UInt32) -> [AFPFileInfo] {
        guard let volID = volumeID else { return [] }

        // Use cache if available
        if dirID == cacheDirectoryID {
            return cachedContents
        }

        let container = ResultContainer<[AFPFileInfo]>()
        let semaphore = DispatchSemaphore(value: 0)
        let currentDirID = self.currentDirectoryID

        Task { [client] in
            do {
                let items = try await client.enumerate(volumeID: volID, directoryID: dirID)
                container.value = items
            } catch {
                container.value = []
            }
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 2.0)
        let result = container.value ?? []

        // Cache if it's the current directory
        if dirID == currentDirID {
            self.cachedContents = result
            self.cacheDirectoryID = dirID
        }

        return result
    }

    /// Synchronously get file/directory info
    private func getFileDirParamsSync(volumeID: UInt16, dirID: UInt32, name: String) -> AFPFileInfo? {
        let container = ResultContainer<AFPFileInfo>()
        let semaphore = DispatchSemaphore(value: 0)

        Task { [client] in
            do {
                let info = try await client.getFileDirParams(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: name
                )
                container.value = info
            } catch {
                // Ignore errors
            }
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 2.0)
        return container.value
    }
}

/// Thread-safe container for passing results from async tasks
private final class ResultContainer<T>: @unchecked Sendable {
    var value: T?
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
