// CLIState.swift
// ClassicShareCLI
//
// Session state management for AFP CLI client

import Foundation
import AFPProtocol
import Shared
import Utilities
import AppleTalkCore

/// Manages the state of an AFP CLI session
final class CLIState: @unchecked Sendable {
    private let _client: AFPClient
    private var _volumeID: UInt16?
    private(set) var volumeName: String = ""
    private var _currentDirectoryID: UInt32 = 2  // Root directory
    private var pathComponents: [String] = []

    /// Whether the session is in read-only mode
    let readOnly: Bool

    // MARK: - Public Accessors for Icon Fetching

    /// The underlying AFP client (for use with IconDisplay and other reusable components)
    var afpClient: AFPClient { _client }

    /// The currently open volume ID, or nil if no volume is open
    var currentVolumeID: UInt16? { _volumeID }

    /// The current directory ID (2 = root)
    var currentDirectoryID: UInt32 { _currentDirectoryID }

    // Cache for tab completion
    private var cachedContents: [AFPFileInfo] = []
    private var cacheDirectoryID: UInt32 = 0

    init(host: String, port: UInt16, readOnly: Bool = false) {
        self._client = AFPClient(host: host, port: port)
        self.readOnly = readOnly
    }

    init(appleTalkInterface: String, serverSLS: AppleTalkAddress, localNode: UInt8, readOnly: Bool = false) {
        self._client = AFPClient(appleTalkInterface: appleTalkInterface, serverSLS: serverSLS, localNode: localNode)
        self.readOnly = readOnly
    }

    init(appleTalkInterface: String, serverSLS: AppleTalkAddress, localNode: UInt8, mode: AppleTalkMode, receiveInterface: String?, readOnly: Bool = false) {
        let factory: @Sendable () throws -> AppleTalkDatagramIO = {
            switch mode {
            case .local:
                return LocalAppleTalkService()
            case .xpc:
                return try createCLIXPCHelperClient()
            }
        }
        let interfaceSpec = (mode == .local && receiveInterface != nil)
            ? "\(appleTalkInterface),\(receiveInterface!)"
            : appleTalkInterface
        self._client = AFPClient(appleTalkInterface: interfaceSpec, serverSLS: serverSLS, localNode: localNode, ioFactory: factory)
        self.readOnly = readOnly
    }

    init(
        appleTalkInterface: String,
        serverSLS: AppleTalkAddress,
        localNode: UInt8,
        ioFactory: @escaping @Sendable () throws -> AppleTalkDatagramIO,
        readOnly: Bool = false
    ) {
        self._client = AFPClient(appleTalkInterface: appleTalkInterface, serverSLS: serverSLS, localNode: localNode, ioFactory: ioFactory)
        self.readOnly = readOnly
    }

    var serverName: String {
        get async { await _client.serverName }
    }

    var currentPath: String {
        if pathComponents.isEmpty {
            return "/\(volumeName)"
        }
        return "/\(volumeName)/\(pathComponents.joined(separator: "/"))"
    }

    // MARK: - Connection

    func connect() async throws {
        try await _client.connect()
        if readOnly {
            await _client.setReadOnly(true)
        }
    }

    func disconnect() async {
        await _client.disconnect()
    }

    func loginGuest() async throws {
        try await _client.loginGuest()
    }

    func login(username: String, password: String) async throws {
        try await _client.login(username: username, password: password)
    }

    // MARK: - Volumes

    func getVolumes() async throws -> [(name: String, hasPassword: Bool)] {
        try await _client.getVolumes()
    }

    func openVolume(_ name: String, password: String? = nil) async throws {
        let id = try await _client.openVolume(name: name, password: password)
        _volumeID = id
        volumeName = name
        _currentDirectoryID = 2  // Root
        pathComponents = []
    }

    func getVolumeStats() async throws -> AFPVolumeInfo {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }
        return try await _client.getVolumeParams(volID)
    }

    // MARK: - Navigation

    func changeDirectory(_ path: AFPPath) async throws {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Handle special cases
        if path.string == "/" || path.isEmpty {
            // Go to volume root
            _currentDirectoryID = 2
            pathComponents = []
            return
        }

        if path.string == ".." {
            // Go up one level
            if pathComponents.isEmpty {
                return  // Already at root
            }

            pathComponents.removeLast()

            if pathComponents.isEmpty {
                // Going back to volume root
                _currentDirectoryID = 2
            } else {
                // Navigate from root to get parent directory ID
                var dirID: UInt32 = 2
                for component in pathComponents {
                    let info = try await _client.getFileDirParams(
                        volumeID: volID,
                        directoryID: dirID,
                        path: component
                    )
                    dirID = info.nodeID
                }
                _currentDirectoryID = dirID
            }
            return
        }

        // Use AFPPath's components (already normalized)
        let components = path.components

        // Navigate one component at a time from current directory
        var dirID = currentDirectoryID
        var builtComponents = pathComponents

        for component in components {
            let info = try await _client.getFileDirParams(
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

        _currentDirectoryID = dirID
        pathComponents = builtComponents
    }

    // MARK: - Directory Listing

    /// Result of listDirectory containing items and the directory they're in
    struct ListDirectoryResult {
        let items: [AFPFileInfo]
        let directoryID: UInt32  // The directory ID that was actually enumerated
        let isSingleFile: Bool   // True if this is info about a single file (not a directory listing)

        init(items: [AFPFileInfo], directoryID: UInt32, isSingleFile: Bool = false) {
            self.items = items
            self.directoryID = directoryID
            self.isSingleFile = isSingleFile
        }
    }

    func listDirectory(path: AFPPath? = nil) async throws -> ListDirectoryResult {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        let dirID: UInt32
        if let path = path, !path.isEmpty {
            let info = try await _client.getFileDirParams(
                volumeID: volID,
                directoryID: currentDirectoryID,
                path: path.string
            )
            if info.isDirectory {
                dirID = info.nodeID
            } else {
                // Path is a file - return just that file's info (like Unix ls)
                return ListDirectoryResult(items: [info], directoryID: currentDirectoryID, isSingleFile: true)
            }
        } else {
            dirID = currentDirectoryID
        }

        let contents = try await _client.enumerate(
            volumeID: volID,
            directoryID: dirID
        )

        // Update cache
        if path == nil {
            cachedContents = contents
            cacheDirectoryID = dirID
        }

        return ListDirectoryResult(items: contents, directoryID: dirID, isSingleFile: false)
    }

    // MARK: - File Info

    func getFileInfo(_ path: AFPPath) async throws -> AFPFileInfo {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        return try await _client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path.string
        )
    }

    // MARK: - File Transfer

    func downloadFile(_ path: AFPPath) async throws -> (data: Data, resourceFork: Data, finderInfo: FinderInfo?) {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Get file info (including FinderInfo)
        let fileInfo = try await _client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path.string
        )

        guard !fileInfo.isDirectory else {
            throw CLIError.isADirectory(path.string)
        }

        // Download data fork
        let data = try await downloadFork(
            volumeID: volID,
            path: path.string,
            resourceFork: false,
            size: Int32(fileInfo.dataForkLength)
        )

        // Download resource fork
        let rsrc = try await downloadFork(
            volumeID: volID,
            path: path.string,
            resourceFork: true,
            size: Int32(fileInfo.resourceForkLength)
        )

        return (data: data, resourceFork: rsrc, finderInfo: fileInfo.finderInfo)
    }

    /// Download progress callback: (currentBytes, totalBytes, isResourceFork)
    typealias DownloadProgressCallback = (Int64, Int64, Bool) -> Void

    /// Download file with progress reporting
    func downloadFileWithProgress(
        _ path: AFPPath,
        progress: @escaping DownloadProgressCallback
    ) async throws -> (data: Data, resourceFork: Data, finderInfo: FinderInfo?) {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Get file info (including FinderInfo)
        let fileInfo = try await _client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path.string
        )

        guard !fileInfo.isDirectory else {
            throw CLIError.isADirectory(path.string)
        }

        // Download data fork with progress
        let data = try await downloadForkWithProgress(
            volumeID: volID,
            path: path.string,
            resourceFork: false,
            size: Int32(fileInfo.dataForkLength),
            progress: { current, total in
                progress(current, total, false)
            }
        )

        // Download resource fork with progress
        let rsrc = try await downloadForkWithProgress(
            volumeID: volID,
            path: path.string,
            resourceFork: true,
            size: Int32(fileInfo.resourceForkLength),
            progress: { current, total in
                progress(current, total, true)
            }
        )

        return (data: data, resourceFork: rsrc, finderInfo: fileInfo.finderInfo)
    }

    /// Get file info without downloading (for checking size before download)
    func getFileSizes(_ path: AFPPath) async throws -> (dataFork: Int64, resourceFork: Int64) {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        let fileInfo = try await _client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path.string
        )

        return (dataFork: fileInfo.dataForkLength, resourceFork: fileInfo.resourceForkLength)
    }

    /// Download only the resource fork of a file
    func downloadResourceFork(_ path: AFPPath) async throws -> Data {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Get file info to check resource fork size
        let fileInfo = try await _client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path.string
        )

        guard !fileInfo.isDirectory else {
            throw CLIError.isADirectory(path.string)
        }

        guard fileInfo.resourceForkLength > 0 else {
            return Data()
        }

        // Download resource fork only
        return try await downloadFork(
            volumeID: volID,
            path: path.string,
            resourceFork: true,
            size: Int32(fileInfo.resourceForkLength)
        )
    }

    /// Read a specific range from a file's resource fork
    /// Supports colon-separated Mac paths (e.g., "Folder:SubFolder:File")
    func readResourceForkRange(_ remotePath: String, offset: Int32, length: Int32) async throws -> Data {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Parse colon-separated Mac path into components
        let (dirComponents, fileName) = parseMacPath(remotePath)

        // Navigate to the target directory if needed
        var navigatedCount = 0
        if !dirComponents.isEmpty {
            for component in dirComponents {
                try await changeDirectory(AFPPath(component))
                navigatedCount += 1
            }
        }

        // Helper to navigate back
        func navigateBack() async {
            for _ in 0..<navigatedCount {
                try? await changeDirectory(AFPPath(".."))
            }
        }

        do {
            let forkRef = try await _client.openFork(
                volumeID: volID,
                directoryID: currentDirectoryID,
                path: fileName,
                resourceFork: true,
                accessMode: .readOnly
            )

            let result: Data
            do {
                result = try await _client.read(
                    forkRefNum: forkRef,
                    offset: offset,
                    length: length
                )
            } catch {
                try? await _client.closeFork(forkRef)
                await navigateBack()
                throw error
            }

            try? await _client.closeFork(forkRef)
            await navigateBack()
            return result
        } catch {
            await navigateBack()
            throw error
        }
    }

    /// Parse a Mac-style colon-separated path into directory components and filename
    /// e.g., "Folder:SubFolder:File" -> (["Folder", "SubFolder"], "File")
    /// Also handles forward-slash paths for compatibility
    private func parseMacPath(_ path: String) -> (dirComponents: [String], fileName: String) {
        // Check if path uses colons (Mac-style) or forward slashes
        let separator: Character = path.contains(":") ? ":" : "/"

        let components = path.split(separator: separator, omittingEmptySubsequences: true).map(String.init)

        if components.isEmpty {
            return ([], path)
        } else if components.count == 1 {
            return ([], components[0])
        } else {
            return (Array(components.dropLast()), components.last!)
        }
    }

    /// Read multiple ranges from a file's resource fork with a single open/close
    /// Much more efficient than multiple readResourceForkRange calls
    /// Supports colon-separated Mac paths (e.g., "Folder:SubFolder:File")
    func readResourceForkRanges(
        _ remotePath: String,
        ranges: [(offset: Int32, length: Int32)]
    ) async throws -> [Data] {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Parse colon-separated Mac path into components
        let (dirComponents, fileName) = parseMacPath(remotePath)

        // Navigate to the target directory if needed
        var navigatedCount = 0
        if !dirComponents.isEmpty {
            for component in dirComponents {
                try await changeDirectory(AFPPath(component))
                navigatedCount += 1
            }
        }

        // Helper to navigate back
        func navigateBack() async {
            for _ in 0..<navigatedCount {
                try? await changeDirectory(AFPPath(".."))
            }
        }

        do {
            let forkRef = try await _client.openFork(
                volumeID: volID,
                directoryID: currentDirectoryID,
                path: fileName,
                resourceFork: true,
                accessMode: .readOnly
            )

            var results: [Data] = []
            do {
                for range in ranges {
                    let data = try await _client.read(
                        forkRefNum: forkRef,
                        offset: range.offset,
                        length: range.length
                    )
                    results.append(data)
                }
            } catch {
                try? await _client.closeFork(forkRef)
                await navigateBack()
                throw error
            }

            try? await _client.closeFork(forkRef)
            await navigateBack()
            return results
        } catch {
            await navigateBack()
            throw error
        }
    }

    private func downloadForkWithProgress(
        volumeID: UInt16,
        path: String,
        resourceFork: Bool,
        size: Int32,
        progress: (Int64, Int64) -> Void
    ) async throws -> Data {
        guard size > 0 else { return Data() }

        let forkRef = try await _client.openFork(
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await _client.closeFork(forkRef)
            }
        }

        var data = Data()
        var offset: Int32 = 0
        let chunkSize: Int32 = 65536  // 64KB chunks
        let totalSize = Int64(size)

        // Report initial progress
        progress(0, totalSize)

        while offset < size {
            let toRead = min(chunkSize, size - offset)
            let chunk = try await _client.read(
                forkRefNum: forkRef,
                offset: offset,
                length: toRead
            )
            data.append(chunk)
            offset += Int32(chunk.count)

            // Report progress
            progress(Int64(offset), totalSize)

            if chunk.isEmpty { break }
        }

        return data
    }

    private func downloadFork(volumeID: UInt16, path: String, resourceFork: Bool, size: Int32) async throws -> Data {
        guard size > 0 else { return Data() }

        let forkRef = try await _client.openFork(
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await _client.closeFork(forkRef)
            }
        }

        var data = Data()
        var offset: Int32 = 0
        let chunkSize: Int32 = 65536  // 64KB chunks

        while offset < size {
            let toRead = min(chunkSize, size - offset)
            let chunk = try await _client.read(
                forkRefNum: forkRef,
                offset: offset,
                length: toRead
            )
            data.append(chunk)
            offset += Int32(chunk.count)

            if chunk.isEmpty { break }
        }

        return data
    }

    func uploadFile(_ localPath: String, remoteName: String, data: Data, resourceFork: Data, finderInfo: FinderInfo?) async throws {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Create the file
        try await _client.createFile(
            volumeID: volID,
            directoryID: currentDirectoryID,
            name: remoteName
        )

        // Upload data fork
        if !data.isEmpty {
            try await uploadFork(
                volumeID: volID,
                path: remoteName,
                resourceFork: false,
                data: data
            )
        }

        // Upload resource fork
        if !resourceFork.isEmpty {
            try await uploadFork(
                volumeID: volID,
                path: remoteName,
                resourceFork: true,
                data: resourceFork
            )
        }

        // Set FinderInfo if available
        if let info = finderInfo {
            try await _client.setFileDirParams(
                volumeID: volID,
                directoryID: currentDirectoryID,
                path: remoteName,
                finderInfo: info
            )
        }
    }

    private func uploadFork(volumeID: UInt16, path: String, resourceFork: Bool, data: Data) async throws {
        let forkRef = try await _client.openFork(
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .write
        )

        defer {
            Task {
                try? await _client.closeFork(forkRef)
            }
        }

        // Write data in chunks
        var offset: Int32 = 0
        let chunkSize = AFPConstants.writeChunkSize

        while offset < Int32(data.count) {
            let end = min(Int(offset) + chunkSize, data.count)
            let chunk = data.subdata(in: Int(offset)..<end)

            _ = try await _client.write(
                forkRefNum: forkRef,
                offset: offset,
                data: chunk
            )

            offset += Int32(chunk.count)
        }

        // Flush
        try await _client.flushFork(forkRef)
    }

    /// Upload progress callback: (currentBytes, totalBytes, isResourceFork)
    typealias UploadProgressCallback = (Int64, Int64, Bool) -> Void

    /// Upload file with progress reporting
    func uploadFileWithProgress(
        _ localPath: String,
        remoteName: String,
        data: Data,
        resourceFork: Data,
        finderInfo: FinderInfo?,
        progress: @escaping UploadProgressCallback
    ) async throws {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Create the file
        try await _client.createFile(
            volumeID: volID,
            directoryID: currentDirectoryID,
            name: remoteName
        )

        let totalSize = Int64(data.count + resourceFork.count)

        // Upload data fork with progress
        if !data.isEmpty {
            try await uploadForkWithProgress(
                volumeID: volID,
                path: remoteName,
                resourceFork: false,
                data: data,
                progress: { current, total in
                    progress(current, totalSize, false)
                }
            )
        }

        // Upload resource fork with progress
        if !resourceFork.isEmpty {
            try await uploadForkWithProgress(
                volumeID: volID,
                path: remoteName,
                resourceFork: true,
                data: resourceFork,
                progress: { current, total in
                    // Add data fork size to show combined progress
                    progress(Int64(data.count) + current, totalSize, true)
                }
            )
        }

        // Set FinderInfo if available
        if let info = finderInfo {
            try await _client.setFileDirParams(
                volumeID: volID,
                directoryID: currentDirectoryID,
                path: remoteName,
                finderInfo: info
            )
        }
    }

    private func uploadForkWithProgress(
        volumeID: UInt16,
        path: String,
        resourceFork: Bool,
        data: Data,
        progress: (Int64, Int64) -> Void
    ) async throws {
        let forkRef = try await _client.openFork(
            volumeID: volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .write
        )

        defer {
            Task {
                try? await _client.closeFork(forkRef)
            }
        }

        // Write data in chunks
        var offset: Int32 = 0
        let chunkSize = AFPConstants.writeChunkSize

        let total = Int64(data.count)

        while offset < Int32(data.count) {
            let end = min(Int(offset) + chunkSize, data.count)
            let chunk = data.subdata(in: Int(offset)..<end)

            _ = try await _client.write(
                forkRefNum: forkRef,
                offset: offset,
                data: chunk
            )

            offset += Int32(chunk.count)
            progress(Int64(offset), total)
        }

        // Flush
        try await _client.flushFork(forkRef)
    }

    func deleteFile(_ path: AFPPath) async throws {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        try await _client.delete(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path.string
        )
    }

    func createDirectory(_ name: AFPPath) async throws {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        _ = try await _client.createDirectory(
            volumeID: volID,
            directoryID: currentDirectoryID,
            name: name.string
        )
    }

    func renameFile(_ oldName: AFPPath, to newName: AFPPath) async throws {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        try await _client.rename(
            volumeID: volID,
            directoryID: currentDirectoryID,
            oldPath: oldName.string,
            newName: newName.string
        )
    }

    func setFileType(_ path: AFPPath, type: String, creator: String) async throws {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        var info = FinderInfo()
        info.fileType = FourCharCode(type)
        info.creator = FourCharCode(creator)

        try await _client.setFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path.string,
            finderInfo: info
        )
    }

    /// Read just the beginning of a remote file (for type detection)
    func readFileHead(_ path: AFPPath, length: Int) async throws -> Data {
        guard let volID = _volumeID else {
            throw CLIError.noVolumeOpen
        }

        // Get file info to verify it exists
        let fileInfo = try await _client.getFileDirParams(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path.string
        )

        guard !fileInfo.isDirectory else {
            throw CLIError.isADirectory(path.string)
        }

        // Open the data fork
        let forkRef = try await _client.openFork(
            volumeID: volID,
            directoryID: currentDirectoryID,
            path: path.string,
            resourceFork: false,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await _client.closeFork(forkRef)
            }
        }

        // Read just what we need
        let toRead = min(Int32(length), Int32(fileInfo.dataForkLength))
        let data = try await _client.read(
            forkRefNum: forkRef,
            offset: 0,
            length: toRead
        )

        return data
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
            // Skip invisible files (like ls without -a)
            let isInvisible = item.attributes.contains(.invisible) ||
                (item.finderInfo?.finderFlags.contains(.isInvisible) ?? false)
            if isInvisible { return false }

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
        guard let volID = _volumeID else { return nil }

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
        guard let volID = _volumeID else { return [] }

        // Use cache if available
        if dirID == cacheDirectoryID {
            return cachedContents
        }

        let container = ResultContainer<[AFPFileInfo]>()
        let semaphore = DispatchSemaphore(value: 0)
        let currentDirID = self.currentDirectoryID

        Task { [_client] in
            do {
                let items = try await _client.enumerate(volumeID: volID, directoryID: dirID)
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

        Task { [_client] in
            do {
                let info = try await _client.getFileDirParams(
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
