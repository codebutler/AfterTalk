// CLIState.swift
// AfterTalkCLI
//
// CLI-specific wrapper around AFPSession.
// Provides tab completion and AFPPath conversion on top of the reusable session.

import Foundation
import AFPProtocol
import AFPSession
import Shared
import ClassicMacFormats
import Utilities
import AppleTalkCore

/// The session of `aft afp connect` with what its commands need beside it, such as the names for tab completion.
final class CLIState: Sendable {
    let session: AFPSession

    /// The folder that was listed last, for tab completion.
    private struct Listing {
        var contents: [AFPFileInfo] = []
        var directoryID: UInt32 = 0
    }

    private let listing = Locked(Listing())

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

        // Keep the names for tab completion
        if path == nil {
            listing.withLock { $0 = Listing(contents: result.items, directoryID: result.directoryID) }
        }

        return result
    }

    // MARK: - File Info

    func getFileInfo(_ path: AFPPath) async throws -> AFPFileInfo {
        let item = try await session.locate(path)
        return try await session.getFileInfo(item.name, in: item.directoryID)
    }

    // MARK: - File Transfer

    /// Gets the bytes transferred so far and the total.
    typealias ProgressCallback = @Sendable (Int64, Int64) -> Void

    func downloadFile(_ path: AFPPath) async throws -> (data: Data, resourceFork: Data, finderInfo: FinderInfo?) {
        let item = try await session.locate(path)
        let result = try await session.download(item.name, in: item.directoryID)
        return (data: result.dataFork, resourceFork: result.resourceFork, finderInfo: result.finderInfo)
    }

    func downloadFileWithProgress(
        _ path: AFPPath,
        progress: @escaping ProgressCallback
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
        progress: @escaping ProgressCallback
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
        listing.withLock { $0 = Listing() }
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
        if let cached: [AFPFileInfo] = listing.withLock({ dirID == $0.directoryID ? $0.contents : nil }) {
            return cached
        }

        let container = Locked<[AFPFileInfo]?>(nil)
        let semaphore = DispatchSemaphore(value: 0)
        let currentDirID = getValueSync { await self.session.directoryID }

        Task.detached { [session = self.session] in
            do {
                let client = await session.afpClient
                let items = try await client.enumerate(volumeID: volID, directoryID: dirID)
                container.withLock { $0 = items }
            } catch {
                container.withLock { $0 = [] }
            }
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 2.0)
        let result = container.withLock { $0 } ?? []

        // Cache if it's the current directory
        if dirID == currentDirID {
            listing.withLock { $0 = Listing(contents: result, directoryID: dirID) }
        }

        return result
    }

    /// Synchronously get file/directory info
    private func getFileDirParamsSync(volumeID: UInt16, dirID: UInt32, name: String) -> AFPFileInfo? {
        let container = Locked<AFPFileInfo?>(nil)
        let semaphore = DispatchSemaphore(value: 0)

        Task.detached { [session = self.session] in
            do {
                let client = await session.afpClient
                let info = try await client.getFileDirParams(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: name
                )
                container.withLock { $0 = info }
            } catch {
                // Ignore errors
            }
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 2.0)
        return container.withLock { $0 }
    }

    /// Helper to synchronously get a value from an async context
    private func getValueSync<T: Sendable>(_ block: @escaping @Sendable () async -> T) -> T {
        let container = Locked<T?>(nil)
        let semaphore = DispatchSemaphore(value: 0)

        Task.detached {
            let value = await block()
            container.withLock { $0 = value }
            semaphore.signal()
        }

        semaphore.wait()
        return container.withLock { $0 }!
    }
}

/// Passes the progress of a transfer on to a closure.
private final class CLIProgressHandler: ProgressHandler, Sendable {
    private let callback: CLIState.ProgressCallback

    init(callback: @escaping CLIState.ProgressCallback) {
        self.callback = callback
    }

    func update(bytesTransferred: Int64, totalBytes: Int64?) {
        callback(bytesTransferred, totalBytes ?? 0)
    }

    func complete() {}
    func failed(_ error: any Error) {}
}
