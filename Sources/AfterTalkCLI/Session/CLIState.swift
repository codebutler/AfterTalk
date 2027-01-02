// CLIState.swift
// AfterTalkCLI
//
// CLI-specific wrapper around AFPSession.
// Provides tab completion and AFPPath conversion on top of the reusable session.

import Foundation
import AFPProtocol
import AFPSession
import Shared
import Utilities
import AppleTalkCore

/// Manages the state of an AFP CLI session
final class CLIState: @unchecked Sendable {
    let session: AFPSession

    // Cache for tab completion (guarded by cacheLock for concurrent REPL/tab-completion access)
    private let cacheLock = NSLock()
    private var cachedContents: [AFPFileInfo] = []
    private var cacheDirectoryID: UInt32 = 0

    /// Initialize with a pre-configured transport
    init(transport: any AFPTransport, readOnly: Bool = false) {
        let config = AFPSessionConfig(
            transport: .tcp(host: "", port: 0),  // unused, transport passed directly
            readOnly: readOnly
        )
        self.session = AFPSession(config: config, transport: transport)
    }

    // MARK: - Accessors (delegate to session)

    var readOnly: Bool {
        get async { await session.readOnly }
    }

    var volumeName: String {
        get async { await session.volumeName ?? "" }
    }

    var afpClient: AFPClient {
        get async { await session.afpClient }
    }

    var currentVolumeID: UInt16? {
        get async { await session.currentVolumeID }
    }

    var currentDirectoryID: UInt32 {
        get async { await session.directoryID }
    }

    var serverName: String {
        get async { await session.serverName }
    }

    var currentPath: String {
        get async { await session.currentPathString }
    }

    var serverMessages: [AFPServerNotice] {
        get async { await session.serverMessages }
    }

    var activeShutdown: AFPShutdownState? {
        get async { await session.activeShutdown }
    }

    func serverEvents() async -> AsyncStream<AFPServerNotice> {
        await session.serverEvents()
    }

    // MARK: - Connection (delegate to session)

    func connect() async throws {
        try await session.connect()
    }

    func disconnect() async {
        await session.disconnect()
    }

    /// Whether the server is gone, after a command failed with `error`.
    ///
    /// Many errors do not say: a local file may be missing, or a read may have timed out once. So unless
    /// the server itself refused the command, this asks it for its volume list (`FPGetSrvrParms`, *Inside
    /// AppleTalk, 2nd Ed.*, Ch. 13), which any logged-in user may read.
    func hasLostConnection(after error: any Error) async -> Bool {
        if let cause = (error as? REPLCommandError)?.cause ?? error as? AFPError, case AFPError.afpError = cause {
            return false
        }
        do {
            _ = try await session.listVolumes()
            return false
        } catch AFPError.afpError {
            return false
        } catch {
            return true
        }
    }

    func loginGuest() async throws {
        try await session.loginGuest()
    }

    func login(username: String, password: String) async throws {
        try await session.login(username: username, password: password)
    }

    func login(method: AFPLoginMethod, username: String, password: String) async throws {
        try await session.login(method: method, username: username, password: password)
    }

    var loggedInUsername: String? {
        get async { await session.loggedInUsername }
    }

    var supportsChangePassword: Bool {
        get async { await session.supportsChangePassword }
    }

    func changePassword(
        username: String,
        oldPassword: String,
        newPassword: String,
        uam: String? = nil
    ) async throws {
        try await session.changePassword(
            username: username,
            oldPassword: oldPassword,
            newPassword: newPassword,
            uam: uam
        )
    }

    // MARK: - Volumes (delegate to session)

    func getVolumes() async throws -> [VolumeListEntry] {
        try await session.listVolumes()
    }

    func openVolume(_ name: String, password: String? = nil) async throws {
        try await session.openVolume(name, password: password)
    }

    func getVolumeStats() async throws -> AFPVolumeInfo {
        try await session.getVolumeStats()
    }

    // MARK: - Navigation (delegate to session, convert AFPPath)

    func changeDirectory(_ path: AFPPath) async throws {
        // "." is where we are already; "/" is the root of the volume.
        if path.isEmpty && !path.isAbsolute {
            return
        }
        try await session.changeDirectory(path.string)
    }

    /// `path` without "..", which means something else in every folder: resolved from the current one.
    func withoutParentRefs(_ path: AFPPath) async -> AFPPath {
        path.leadingParentCount == 0 ? path : path.resolved(against: await session.directoryPath)
    }

    /// Runs `body` in the folder holding the item at `path`, passing its name there ("/" for the
    /// root of the volume), then returns to the current directory.
    func inParent(of path: AFPPath, _ body: (AFPPath) async throws -> Void) async throws {
        let path = await withoutParentRefs(path)
        let parent = path.parent
        let here = await session.directoryPath
        if !parent.isEmpty || parent.isAbsolute { try await session.changeDirectory(parent.string) }
        do {
            try await body(path.isEmpty ? path : AFPPath(components: [path.filename]))
        } catch {
            if await session.directoryPath != here { try? await session.changeDirectory(here.string) }
            throw error
        }
        if await session.directoryPath != here { try await session.changeDirectory(here.string) }
    }

    // MARK: - Directory Listing

    func listDirectory(path: AFPPath? = nil) async throws -> ListDirectoryResult {
        let result: ListDirectoryResult
        if let path {
            let item = try await session.locate(path)
            result = try await session.listDirectory(item.name, in: item.directoryID)
        } else {
            result = try await session.listDirectory()
        }

        // Update cache for tab completion
        if path == nil {
            cacheLock.withLock {
                cachedContents = result.items
                cacheDirectoryID = result.directoryID
            }
        }

        return result
    }

    // MARK: - File Info

    func getFileInfo(_ path: AFPPath) async throws -> AFPFileInfo {
        let item = try await session.locate(path)
        return try await session.getFileInfo(item.name, in: item.directoryID)
    }

    // MARK: - File Transfer

    /// Download progress callback: (currentBytes, totalBytes, isResourceFork)
    typealias DownloadProgressCallback = (Int64, Int64, Bool) -> Void

    func downloadFile(_ path: AFPPath) async throws -> (data: Data, resourceFork: Data, finderInfo: FinderInfo?) {
        let item = try await session.locate(path)
        let result = try await session.download(item.name, in: item.directoryID)
        return (data: result.dataFork, resourceFork: result.resourceFork, finderInfo: result.finderInfo)
    }

    func downloadFileWithProgress(
        _ path: AFPPath,
        progress: @escaping DownloadProgressCallback
    ) async throws -> (data: Data, resourceFork: Data, finderInfo: FinderInfo?) {
        let handler = CLIProgressHandler(callback: progress)
        let item = try await session.locate(path)
        let result = try await session.download(item.name, in: item.directoryID, progress: handler)
        return (data: result.dataFork, resourceFork: result.resourceFork, finderInfo: result.finderInfo)
    }

    func getFileSizes(_ path: AFPPath) async throws -> (dataFork: Int64, resourceFork: Int64) {
        let item = try await session.locate(path)
        return try await session.getFileSizes(item.name, in: item.directoryID)
    }

    func downloadResourceFork(_ path: AFPPath) async throws -> Data {
        let item = try await session.locate(path)
        return try await session.downloadResourceFork(item.name, in: item.directoryID)
    }

    func readResourceForkRange(_ remotePath: String, offset: Int32, length: Int32) async throws -> Data {
        try await session.readResourceForkRange(remotePath, offset: offset, length: length)
    }

    func readResourceForkRanges(
        _ remotePath: String,
        ranges: [(offset: Int32, length: Int32)]
    ) async throws -> [Data] {
        try await session.readResourceForkRanges(remotePath, ranges: ranges)
    }

    func readFileHead(_ path: AFPPath, length: Int) async throws -> Data {
        let item = try await session.locate(path)
        return try await session.readFileHead(item.name, in: item.directoryID, length: length)
    }

    /// Upload progress callback: (currentBytes, totalBytes, isResourceFork)
    typealias UploadProgressCallback = (Int64, Int64, Bool) -> Void

    func uploadFile(_ localPath: String, remoteName: String, data: Data, resourceFork: Data, finderInfo: FinderInfo?) async throws {
        try await session.upload(
            data,
            resourceFork: resourceFork,
            finderInfo: finderInfo,
            to: remoteName
        )
    }

    func uploadFileWithProgress(
        _ localPath: String,
        remoteName: String,
        data: Data,
        resourceFork: Data,
        finderInfo: FinderInfo?,
        progress: @escaping UploadProgressCallback
    ) async throws {
        let handler = CLIProgressHandler(callback: progress)
        try await session.upload(
            data,
            resourceFork: resourceFork,
            finderInfo: finderInfo,
            to: remoteName,
            progress: handler
        )
    }

    // MARK: - File Operations

    func deleteFile(_ path: AFPPath) async throws {
        let item = try await session.locate(path)
        try await session.delete(item.name, in: item.directoryID)
    }

    func createDirectory(_ path: AFPPath) async throws {
        let item = try await session.locate(path)
        try await session.createDirectory(item.name, in: item.directoryID)
    }

    /// Renames an item in its folder. `newName` is one name, or the full path of the new name.
    func renameFile(_ path: AFPPath, to newName: AFPPath) async throws {
        let item = try await session.locate(path)
        // The new name's folder, if it has one, has to be the item's.
        var sameFolder = newName.isSingleComponent && !newName.isAbsolute
        if !sameFolder { sameFolder = try await session.locate(newName).directoryID == item.directoryID }
        guard sameFolder, !newName.isEmpty, newName.filename != ".." else {
            throw CLIError.commandFailed("mv cannot move an item to another folder. For a \"/\" inside a name, type \":\".")
        }
        try await session.rename(from: item.name, to: newName.filename, in: item.directoryID)
    }

    func setFileType(_ path: AFPPath, type: String, creator: String) async throws {
        let item = try await session.locate(path)
        try await session.setTypeCreator(item.name, in: item.directoryID, type: type, creator: creator)
    }

    // MARK: - Tab Completion

    func completeRemotePath(_ partial: String, directoriesOnly: Bool) -> [String] {
        // Split into directory path and name prefix
        // A name in a path is typed with ":" for each "/" in it (AFPPath.names(inTyped:)).
        let components = partial.split(separator: "/", omittingEmptySubsequences: false).map(String.init)

        if components.count <= 1 {
            // No subdirectory - complete in current directory
            let dirID = getValueSync { await self.session.directoryID }
            return completeInDirectory(
                dirID,
                prefix: partial,
                directoriesOnly: directoriesOnly,
                pathPrefix: ""
            )
        }

        // Has subdirectory prefix - resolve and complete inside it
        let dirComponents = Array(components.dropLast())
        let namePrefix = components.last ?? ""
        let pathPrefix = dirComponents.joined(separator: "/") + "/"

        // Resolve the subdirectory path
        guard let targetDirID = resolveDirectorySync(AFPPath(pathPrefix)) else {
            return []
        }

        return completeInDirectory(
            targetDirID,
            prefix: namePrefix,
            directoriesOnly: directoriesOnly,
            pathPrefix: pathPrefix
        )
    }

    /// Forgets the folder contents kept for tab completion, because a command may change them.
    func forgetCompletions() {
        cacheLock.withLock {
            cachedContents = []
            cacheDirectoryID = 0
        }
    }

    private func completeInDirectory(
        _ dirID: UInt32,
        prefix: String,
        directoriesOnly: Bool,
        pathPrefix: String
    ) -> [String] {
        // Fetch directory contents
        let contents = fetchDirectorySync(dirID)

        let items = contents.filter { item in
            // Skip invisible files (like ls without -a)
            let isInvisible = item.attributes.contains(.invisible) ||
                (item.finderInfo?.finderFlags.contains(.isInvisible) ?? false)
            if isInvisible { return false }

            let nameMatches = AFPPath.typed(item.name).lowercased().hasPrefix(prefix.lowercased())
            if directoriesOnly {
                return nameMatches && item.isDirectory
            }
            return nameMatches
        }

        return items.map { item in
            let typedName = AFPPath.typed(item.name)
            let name = item.isDirectory ? typedName + "/" : typedName
            return pathPrefix + name
        }
    }

    /// Resolve the path of a directory to its ID
    private func resolveDirectorySync(_ path: AFPPath) -> UInt32? {
        let volID = getValueSync { await self.session.currentVolumeID }
        guard let volID else { return nil }
        let startDirID = getValueSync { await self.session.directoryID }
        let path = getValueSync { await self.withoutParentRefs(path) }

        var dirID = path.isAbsolute ? 2 : startDirID

        for component in path.components {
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
        let volID = getValueSync { await self.session.currentVolumeID }
        guard let volID else { return [] }

        // Use cache if available
        if let cached: [AFPFileInfo] = cacheLock.withLock({ dirID == cacheDirectoryID ? cachedContents : nil }) {
            return cached
        }

        let container = ResultContainer<[AFPFileInfo]>()
        let semaphore = DispatchSemaphore(value: 0)
        let currentDirID = getValueSync { await self.session.directoryID }

        Task.detached { [session = self.session] in
            do {
                let client = await session.afpClient
                let items = try await client.enumerate(volumeID: volID, directoryID: dirID)
                container.set(items)
            } catch {
                container.set([])
            }
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 2.0)
        let result = container.get() ?? []

        // Cache if it's the current directory
        if dirID == currentDirID {
            cacheLock.withLock {
                self.cachedContents = result
                self.cacheDirectoryID = dirID
            }
        }

        return result
    }

    /// Synchronously get file/directory info
    private func getFileDirParamsSync(volumeID: UInt16, dirID: UInt32, name: String) -> AFPFileInfo? {
        let container = ResultContainer<AFPFileInfo>()
        let semaphore = DispatchSemaphore(value: 0)

        Task.detached { [session = self.session] in
            do {
                let client = await session.afpClient
                let info = try await client.getFileDirParams(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: name
                )
                container.set(info)
            } catch {
                // Ignore errors
            }
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 2.0)
        return container.get()
    }

    /// Helper to synchronously get a value from an async context
    private func getValueSync<T: Sendable>(_ block: @escaping @Sendable () async -> T) -> T {
        let container = ResultContainer<T>()
        let semaphore = DispatchSemaphore(value: 0)

        Task.detached {
            container.set(await block())
            semaphore.signal()
        }

        semaphore.wait()
        return container.get()!
    }
}

/// Thread-safe lock-protected container for passing results from async tasks
private final class ResultContainer<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T?

    func set(_ value: T?) {
        lock.lock()
        storage = value
        lock.unlock()
    }

    func get() -> T? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// CLI progress handler that bridges ProgressHandler to simple callbacks
private final class CLIProgressHandler: ProgressHandler, @unchecked Sendable {
    private let callback: (Int64, Int64, Bool) -> Void
    private var isResourceFork = false

    init(callback: @escaping (Int64, Int64, Bool) -> Void) {
        self.callback = callback
    }

    func update(bytesTransferred: Int64, totalBytes: Int64?) {
        callback(bytesTransferred, totalBytes ?? 0, isResourceFork)
    }

    func complete() {}
    func failed(_ error: any Error) {}
}
