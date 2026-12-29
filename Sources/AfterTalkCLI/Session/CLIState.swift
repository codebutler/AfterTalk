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

    func loginGuest() async throws {
        try await session.loginGuest()
    }

    func login(username: String, password: String) async throws {
        try await session.login(username: username, password: password)
    }

    func login(method: AFPLoginMethod, username: String, password: String) async throws {
        let client = await session.afpClient
        let useUTF8 = await client.afpVersion >= .afp30 && (method == .dhx2 || method == .dhcast128)
        let userBytes: [UInt8] = useUTF8
            ? Array(username.utf8)
            : Array(MacRomanCodec.encode(username) ?? Data(username.utf8))
        var passwordBytes: [UInt8] = useUTF8
            ? Array(password.utf8)
            : Array(MacRomanCodec.encode(password) ?? Data(password.utf8))
        defer { passwordBytes.zeroFill() }
        try await session.login(method: method, user: userBytes, password: passwordBytes)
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
        if path.isEmpty || path.string == "." {
            return
        }
        try await session.changeDirectory(path.string)
    }

    // MARK: - Directory Listing

    func listDirectory(path: AFPPath? = nil) async throws -> ListDirectoryResult {
        let pathStr = path?.string
        let result = try await session.listDirectory(pathStr)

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
        try await session.getFileInfo(path.string)
    }

    // MARK: - File Transfer

    /// Download progress callback: (currentBytes, totalBytes, isResourceFork)
    typealias DownloadProgressCallback = (Int64, Int64, Bool) -> Void

    func downloadFile(_ path: AFPPath) async throws -> (data: Data, resourceFork: Data, finderInfo: FinderInfo?) {
        let result = try await session.download(path.string)
        return (data: result.dataFork, resourceFork: result.resourceFork, finderInfo: result.finderInfo)
    }

    func downloadFileWithProgress(
        _ path: AFPPath,
        progress: @escaping DownloadProgressCallback
    ) async throws -> (data: Data, resourceFork: Data, finderInfo: FinderInfo?) {
        let handler = CLIProgressHandler(callback: progress)
        let result = try await session.download(path.string, progress: handler)
        return (data: result.dataFork, resourceFork: result.resourceFork, finderInfo: result.finderInfo)
    }

    func getFileSizes(_ path: AFPPath) async throws -> (dataFork: Int64, resourceFork: Int64) {
        try await session.getFileSizes(path.string)
    }

    func downloadResourceFork(_ path: AFPPath) async throws -> Data {
        try await session.downloadResourceFork(path.string)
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
        try await session.readFileHead(path.string, length: length)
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
        try await session.delete(path.string)
    }

    func createDirectory(_ name: AFPPath) async throws {
        try await session.createDirectory(name.string)
    }

    func renameFile(_ oldName: AFPPath, to newName: AFPPath) async throws {
        try await session.rename(from: oldName.string, to: newName.string)
    }

    func setFileType(_ path: AFPPath, type: String, creator: String) async throws {
        try await session.setTypeCreator(path.string, type: type, creator: creator)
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
            let dirID = getValueSync { await self.session.directoryID }
            return completeInDirectory(
                dirID,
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
        let volID = getValueSync { await self.session.currentVolumeID }
        guard let volID else { return nil }
        let startDirID = getValueSync { await self.session.directoryID }

        var dirID = startDirID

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
