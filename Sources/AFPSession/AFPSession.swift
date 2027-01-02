// AFPSession.swift
// AFPSession
//
// High-level AFP session management for client applications.
// Provides a clean API for connecting to AFP servers and managing files.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AFPProtocol
import AppleTalkCore
public import Shared
public import ClassicMacFormats
import Utilities
import Logging

/// One connection to a file server, with the calls that the app and `aft` need.
public actor AFPSession {
    private let logger = Logger(label: "com.codebutler.afpertalk.session")

    public let config: AFPSessionConfig
    private let client: AFPClient

    // Session state
    private var _isConnected = false
    private var _isLoggedIn = false
    private var _loggedInUsername: String?
    private var openVolumes: [String: OpenVolume] = [:]
    public private(set) var currentVolumeName: String?
    private var currentPath: [String] = []
    private var currentDirectoryID: UInt32 = 2  // Root
    private var lifecycleGeneration: UInt64 = 0
    private var navigationGeneration: UInt64 = 0

    public init(config: AFPSessionConfig, transport: any AFPTransport) {
        self.config = config
        self.client = AFPClient(transport: transport)
    }

    // MARK: - Connection Lifecycle

    /// Connect to the AFP server (network only, no authentication)
    public func connect() async throws {
        guard !_isConnected else { return }
        let gen = lifecycleGeneration
        try await client.connect()
        guard lifecycleGeneration == gen else {
            await client.disconnect()
            throw AFPSessionError.notConnected
        }
        _isConnected = true
        logger.info("Connected to server")
    }

    /// Login with username and password. An unencrypted password is only sent with `allowCleartext`
    /// (see `AFPClient.login(username:password:allowCleartext:)`).
    public func login(username: String, password: String, allowCleartext: Bool = false) async throws {
        guard _isConnected else { throw AFPSessionError.notConnected }
        let gen = lifecycleGeneration
        try await client.login(username: username, password: password, allowCleartext: allowCleartext)
        guard lifecycleGeneration == gen, _isConnected else {
            throw AFPSessionError.notConnected
        }
        _loggedInUsername = username
        _isLoggedIn = true
        if readOnly {
            await client.setReadOnly(true)
        }
        logger.info("Logged in as \(username)")
    }

    /// Log in with a UAM by number, the user name and password passed
    /// verbatim (see `AFPClient.login(method:user:password:)`).
    public func login(method: AFPLoginMethod, user: [UInt8], password: [UInt8]) async throws {
        guard _isConnected else { throw AFPSessionError.notConnected }
        let gen = lifecycleGeneration
        try await client.login(method: method, user: user, password: password)
        guard lifecycleGeneration == gen, _isConnected else {
            throw AFPSessionError.notConnected
        }
        _loggedInUsername = MacRomanCodec.decode(user) ?? String(decoding: user, as: UTF8.self)
        _isLoggedIn = true
        if readOnly {
            await client.setReadOnly(true)
        }
    }

    /// Login as guest
    public func loginGuest() async throws {
        guard _isConnected else { throw AFPSessionError.notConnected }
        let gen = lifecycleGeneration
        try await client.loginGuest()
        guard lifecycleGeneration == gen, _isConnected else {
            throw AFPSessionError.notConnected
        }
        _loggedInUsername = nil
        _isLoggedIn = true
        if readOnly {
            await client.setReadOnly(true)
        }
        logger.info("Logged in as guest")
    }

    /// Convenience: connect, login (using config credentials), and open initial volume
    public func connectAndLogin() async throws {
        try await connect()

        if let username = config.username, let password = config.password {
            try await login(username: username, password: password)
        } else {
            try await loginGuest()
        }

        if let volume = config.initialVolume {
            try await openVolume(volume)
        }
    }

    /// Disconnect from the server
    public func disconnect() async {
        lifecycleGeneration &+= 1
        navigationGeneration &+= 1
        let volumesToClose = Array(openVolumes.values)
        openVolumes.removeAll()
        currentVolumeName = nil
        currentPath = []
        currentDirectoryID = 2
        _isConnected = false
        _isLoggedIn = false
        _loggedInUsername = nil

        // Close the volumes if the server still answers. Closing the connection ends the wait for one that does not.
        let limit = Task { [client] in
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            await client.disconnect()
        }
        for volume in volumesToClose {
            try? await client.closeVolume(volume.volumeID)
        }
        limit.cancel()
        await limit.value

        await client.disconnect()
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

    /// Username of the currently authenticated registered user, or `nil` for guest / unauthenticated sessions.
    public var loggedInUsername: String? {
        _loggedInUsername
    }

    /// True if the connected server advertised `SupportsChgPwd` (`0x0002`) in `FPGetSrvrInfo`.
    public var supportsChangePassword: Bool {
        get async { await client.supportsChangePassword }
    }

    /// True if login returned `-5041`/`-5042`/`-5045` and the session requires `FPChangePassword` (`0x24`).
    public var requiresPasswordChange: Bool {
        get async { await client.requiresPasswordChange }
    }

    /// Change the authenticated user's password via `FPChangePassword` (`0x24`).
    ///
    /// Supports Cleartext, Randnum (with automatic 2-Way fallback), and 2-round-trip DHCAST128.
    /// Completing a password change after a forced `-5041`/`-5042`/`-5045` login unlocks the session.
    public func changePassword(
        username: String,
        oldPassword: String,
        newPassword: String,
        uam: String? = nil
    ) async throws {
        guard _isConnected else { throw AFPSessionError.notConnected }
        let needsChange = await client.requiresPasswordChange
        guard _isLoggedIn || needsChange else { throw AFPSessionError.notLoggedIn }
        try await client.changePassword(
            username: username,
            oldPassword: oldPassword,
            newPassword: newPassword,
            uam: uam
        )
        if needsChange {
            _isLoggedIn = true
            if readOnly {
                await client.setReadOnly(true)
            }
        }
    }

    /// Whether the session is in read-only mode
    public var readOnly: Bool {
        config.readOnly
    }

    /// The server name
    public var serverName: String {
        get async { await client.serverName }
    }

    /// Currently active volume ID, if a volume is open.
    public var activeVolumeID: UInt16? {
        guard let name = currentVolumeName else { return nil }
        return openVolumes[name]?.volumeID
    }

    // MARK: - Server Messages & Attention Events

    /// Chronological history of `AFPServerNotice` events received during this session
    /// (login greetings fetched via `FPGetSrvrMsg(type: .login)` plus live ASP/DSI Attention notices).
    public var serverMessages: [AFPServerNotice] {
        get async { await client.serverMessages }
    }

    /// Currently active server shutdown countdown (`0x8000`) or crash (`0x4000`) notice, if any.
    /// Cleared automatically if the server cancels the shutdown (`0x8FFF`/`0x9FFF`/`0xAFFF`/`0xBFFF`).
    public var activeShutdown: AFPShutdownState? {
        get async { await client.activeShutdown }
    }

    /// Subscribe to a live `AsyncStream` of decoded `AFPServerNotice` events from both
    /// post-login `FPGetSrvrMsg` retrieval and asynchronous ASP/DSI Attention packets.
    public func serverEvents() async -> AsyncStream<AFPServerNotice> {
        await client.serverEvents()
    }

    /// Explicitly fetch the login greeting (`type: .login` = `0`) or live server message
    /// (`type: .server` = `1`) via `FPGetSrvrMsg` (`0x26`, *AFP Version 2.1* pp. 13–14).
    public func getServerMessage(type: AFPServerMessageType) async throws -> String {
        guard _isLoggedIn else {
            throw AFPSessionError.notLoggedIn
        }
        return try await client.getServerMessage(type: type)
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
        let gen = lifecycleGeneration
        let volumeID = try await client.openVolume(name: name, password: password)
        guard lifecycleGeneration == gen, _isLoggedIn else {
            try? await client.closeVolume(volumeID)
            throw AFPSessionError.notLoggedIn
        }
        navigationGeneration &+= 1
        openVolumes[name] = OpenVolume(name: name, volumeID: volumeID)
        currentVolumeName = name
        currentPath = []
        currentDirectoryID = 2

        logger.info("Opened volume '\(name)' (ID: \(volumeID))")
    }

    /// Makes a volume that this session already has open the current one, at its root folder.
    ///
    /// Unlike ``openVolume(_:password:)`` this sends nothing to the server, so it needs no password.
    /// - Returns: `false` when the volume is not open.
    public func selectOpenVolume(_ name: String) -> Bool {
        guard openVolumes[name] != nil else { return false }
        navigationGeneration &+= 1
        currentVolumeName = name
        currentPath = []
        currentDirectoryID = 2
        return true
    }

    /// Close a volume
    public func closeVolume(_ name: String) async throws {
        guard let volume = openVolumes[name] else {
            throw AFPSessionError.volumeNotOpen(name)
        }

        try await client.closeVolume(volume.volumeID)
        if openVolumes[name]?.volumeID == volume.volumeID {
            openVolumes.removeValue(forKey: name)
        }

        if currentVolumeName == name {
            navigationGeneration &+= 1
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

    /// Asks the server for the open volume's parameters, to find out whether an earlier error
    /// concerned one item or the whole session. Any other answer, even an error, is a yes.
    public func isResponding() async -> Bool {
        do {
            _ = try await getVolumeStats()
            return true
        } catch AFPError.afpError(let code, _) {
            // *Inside AppleTalk, 2nd Ed.*, Ch. 13, result codes: no session, no server, or no
            // valid login.
            switch AFPResultCode(rawValue: code) {
            case .sessClsd, .noServer, .serverGoingDown, .userNotAuth: return false
            default: return true
            }
        } catch {
            return false
        }
    }

    // MARK: - Navigation

    /// Get the current working path, in the form a path is typed (``AFPPath/names(inTyped:)``)
    public func getCurrentPath() -> String {
        guard let volumeName = currentVolumeName else {
            return "/"
        }
        if currentPath.isEmpty {
            return "/\(volumeName)"
        }
        return "/\(volumeName)/\(currentPath.map(AFPPath.typed).joined(separator: "/"))"
    }

    /// The current directory, seen from the volume root.
    public var directoryPath: AFPPath { AFPPath(components: currentPath, isAbsolute: true) }

    /// Change to the directory at a typed path (``AFPPath/names(inTyped:)``).
    public func changeDirectory(_ path: String) async throws {
        try await changeDirectory(AFPPath.names(inTyped: path), fromRoot: path.isEmpty || AFPPath.isFromRoot(typed: path))
    }

    /// Change to the directory `name` in the current one. The name is exact: "/" is part of it.
    public func changeDirectory(named name: String) async throws {
        try await changeDirectory([name], fromRoot: false)
    }

    private func changeDirectory(_ names: [String], fromRoot: Bool) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        // Handle root
        if fromRoot && names.isEmpty {
            navigationGeneration &+= 1
            currentPath = []
            currentDirectoryID = 2
            return
        }

        let startLifecycleGen = lifecycleGeneration
        let startNavGen = navigationGeneration

        let (newPath, dirID) = try await resolveDirectory(names, fromRoot: fromRoot, volumeID: volume.volumeID)

        // Re-verify session, active volume, and navigation epoch after `await` so a concurrent
        // volume switch, close, disconnect, or newer `changeDirectory` is never clobbered.
        guard lifecycleGeneration == startLifecycleGen,
              currentVolumeName == volumeName,
              openVolumes[volumeName]?.volumeID == volume.volumeID,
              navigationGeneration == startNavGen else {
            return
        }

        navigationGeneration &+= 1
        currentPath = newPath
        currentDirectoryID = dirID
    }

    /// The ID of the directory at the typed `path`, without changing the current directory.
    func directoryID(atPath path: String) async throws -> UInt32 {
        let (volume, _) = try requireVolume()
        return try await resolveDirectory(
            AFPPath.names(inTyped: path), fromRoot: AFPPath.isFromRoot(typed: path), volumeID: volume.volumeID
        ).directoryID
    }

    /// Where the item at `path` is: the ID of its folder, and its exact name in there. The name is
    /// empty when the path means a folder itself ("..", "/" or the current one).
    public func locate(_ path: AFPPath) async throws -> (directoryID: UInt32, name: String) {
        let (volume, _) = try requireVolume()
        let isItem = !path.isEmpty && path.filename != ".."
        let folder = isItem ? path.parent : path
        if folder.isEmpty && !folder.isAbsolute { return (currentDirectoryID, path.filename) }
        let directoryID = try await resolveDirectory(
            folder.components, fromRoot: folder.isAbsolute, volumeID: volume.volumeID
        ).directoryID
        return (directoryID, isItem ? path.filename : "")
    }

    /// Walks down `components`, which are exact names, one at a time, from the volume root (directory
    /// ID 2, *Inside AppleTalk, 2nd Ed.*, Ch. 13, "Directory IDs") or from the current directory.
    private func resolveDirectory(
        _ components: [String], fromRoot: Bool, volumeID: UInt16
    ) async throws -> (path: [String], directoryID: UInt32) {
        var dirID: UInt32 = fromRoot ? 2 : currentDirectoryID
        var newPath = fromRoot ? [] : currentPath

        for component in components {
            if component == ".." {
                if !newPath.isEmpty {
                    newPath.removeLast()
                    // Re-navigate from root to find parent dirID
                    dirID = 2
                    for p in newPath {
                        let info = try await client.getFileDirParams(
                            volumeID: volumeID,
                            directoryID: dirID,
                            path: p
                        )
                        dirID = info.nodeID
                    }
                }
            } else if component != "." {
                let info = try await client.getFileDirParams(
                    volumeID: volumeID,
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

        return (newPath, dirID)
    }

    /// List contents of the current directory or specified path
    ///
    /// `path` is the exact name of an item in the folder `directoryID`, by default the current one.
    public func listDirectory(_ path: String? = nil, in directoryID: UInt32? = nil) async throws -> ListDirectoryResult {
        let (volume, _) = try requireVolume()

        let parentID = directoryID ?? currentDirectoryID
        var dirID = parentID

        if let p = path, !p.isEmpty {
            let info = try await client.getFileDirParams(
                volumeID: volume.volumeID,
                directoryID: parentID,
                path: p
            )
            if info.isDirectory {
                dirID = info.nodeID
            } else {
                // Single file - return just that file's info
                return ListDirectoryResult(items: [info], directoryID: parentID, isSingleFile: true)
            }
        }

        let items = try await client.enumerate(volumeID: volume.volumeID, directoryID: dirID)
        return ListDirectoryResult(items: items, directoryID: dirID, isSingleFile: false)
    }

    /// List a directory by ID, without changing the current directory.
    ///
    /// A Mac name may contain "/", which ``changeDirectory(_:)`` takes as a separator. The ID
    /// from the parent's listing has no such ambiguity.
    func listDirectory(directoryID: UInt32) async throws -> [AFPFileInfo] {
        let (volume, _) = try requireVolume()
        return try await client.enumerate(volumeID: volume.volumeID, directoryID: directoryID)
    }

    // MARK: - File Information

    // Below, `path` is the exact name of an item in the folder `directoryID`, by default the current
    // one. For a path someone typed, `locate(_:)` gives both.

    /// Get info about a file or directory
    public func getFileInfo(_ path: String, in directoryID: UInt32? = nil) async throws -> AFPFileInfo {
        let (volume, _) = try requireVolume()

        return try await client.getFileDirParams(
            volumeID: volume.volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            path: path
        )
    }

    /// Get fork sizes for a file without downloading it
    public func getFileSizes(_ path: String, in directoryID: UInt32? = nil) async throws -> (dataFork: Int64, resourceFork: Int64) {
        let info = try await getFileInfo(path, in: directoryID)
        return (dataFork: info.dataForkLength, resourceFork: info.resourceForkLength)
    }

    /// Read the beginning of a file's data fork (e.g., for type detection)
    public func readFileHead(_ path: String, in directoryID: UInt32? = nil, length: Int) async throws -> Data {
        let (volume, _) = try requireVolume()

        let forkRef = try await client.openFork(
            volumeID: volume.volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            path: path,
            resourceFork: false,
            accessMode: .readOnly
        )
        defer { Task { try? await client.closeFork(forkRef) } }

        return try await client.read(
            forkRefNum: forkRef,
            offset: 0,
            length: Int32(length)
        )
    }

    /// Reads up to `length` bytes of a fork from `offset`, less only where the fork ends.
    public func readFork(
        _ path: String, in directoryID: UInt32? = nil, resourceFork: Bool = false, offset: Int64, length: Int64
    ) async throws -> Data {
        let (volume, _) = try requireVolume()
        guard length > 0 else { return Data() }
        return try await Self.readFork(
            client: client,
            volumeID: volume.volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            range: offset..<offset + length
        )
    }

    /// Download only the resource fork of a file
    public func downloadResourceFork(_ path: String, in directoryID: UInt32? = nil) async throws -> Data {
        let (volume, _) = try requireVolume()

        let info = try await getFileInfo(path, in: directoryID)
        guard info.resourceForkLength > 0 else { return Data() }

        return try await downloadFork(
            volumeID: volume.volumeID,
            directoryID: directoryID,
            path: path,
            resourceFork: true,
            size: info.resourceForkLength,
            totalSize: info.resourceForkLength,
            baseProgress: 0,
            progress: nil
        )
    }

    /// Read a specific byte range from a file's resource fork
    public func readResourceForkRange(_ path: String, in directoryID: UInt32? = nil, offset: Int32, length: Int32) async throws -> Data {
        let (volume, _) = try requireVolume()

        let forkRef = try await client.openFork(
            volumeID: volume.volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            path: path,
            resourceFork: true,
            accessMode: .readOnly
        )
        defer { Task { try? await client.closeFork(forkRef) } }

        return try await client.read(forkRefNum: forkRef, offset: offset, length: length)
    }

    /// Read multiple byte ranges from a file's resource fork (single open/close)
    public func readResourceForkRanges(_ path: String, in directoryID: UInt32? = nil, ranges: [(offset: Int32, length: Int32)]) async throws -> [Data] {
        let (volume, _) = try requireVolume()

        let forkRef = try await client.openFork(
            volumeID: volume.volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            path: path,
            resourceFork: true,
            accessMode: .readOnly
        )
        defer { Task { try? await client.closeFork(forkRef) } }

        var results: [Data] = []
        for range in ranges {
            let data = try await client.read(forkRefNum: forkRef, offset: range.offset, length: range.length)
            results.append(data)
        }
        return results
    }

    // MARK: - File Transfer

    /// Download a file
    public func download(
        _ remotePath: String,
        in directoryID: UInt32? = nil,
        progress: (any ProgressHandler)? = nil
    ) async throws -> DownloadedFile {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        // Get file info
        let fileInfo = try await client.getFileDirParams(
            volumeID: volume.volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            path: remotePath
        )

        guard !fileInfo.isDirectory else {
            throw AFPSessionError.isADirectory(remotePath)
        }

        let totalSize = fileInfo.dataForkLength.saturatingAdd(fileInfo.resourceForkLength)

        // Download data fork
        var dataFork = Data()
        if fileInfo.dataForkLength > 0 {
            dataFork = try await downloadFork(
                volumeID: volume.volumeID,
                directoryID: directoryID,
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
                directoryID: directoryID,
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
        in directoryID: UInt32? = nil,
        progress: (any ProgressHandler)? = nil
    ) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        // The same folder throughout, also if someone changes the current one meanwhile.
        let directoryID = directoryID ?? currentDirectoryID

        // Create file. In a task of its own: once the request is out, only the reply tells whether there
        // is a file to clean up.
        try await Task { [client] in
            try await client.createFile(
                volumeID: volume.volumeID,
                directoryID: directoryID,
                name: remotePath
            )
        }.value
        do {
            try Task.checkCancellation()
            try await uploadContents(
                localData, resourceFork: resourceFork, finderInfo: finderInfo, to: remotePath,
                in: directoryID, volumeID: volume.volumeID, progress: progress
            )
        } catch {
            // Half a file must not pass for the whole one.
            await Task { [self] in try? await delete(remotePath, in: directoryID) }.value
            throw error
        }
        progress?.complete()
    }

    /// Writes the forks and Finder information of a file that ``upload(_:resourceFork:finderInfo:to:in:progress:)`` created.
    private func uploadContents(
        _ localData: Data, resourceFork: Data, finderInfo: FinderInfo?, to remotePath: String,
        in directoryID: UInt32, volumeID: UInt16, progress: (any ProgressHandler)?
    ) async throws {
        let totalSize = Int64(localData.count + resourceFork.count)

        // Upload data fork
        if !localData.isEmpty {
            try await uploadFork(
                volumeID: volumeID,
                directoryID: directoryID,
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
                volumeID: volumeID,
                directoryID: directoryID,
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
                volumeID: volumeID,
                directoryID: directoryID,
                path: remotePath,
                finderInfo: info
            )
        }
    }

    // MARK: - Fork Access

    /// Open a fork of a file in the current directory with an explicit AFP
    /// access mode. Returns the fork reference for `writeFork`/`closeFork`.
    public func openFork(_ path: String, resourceFork: Bool = false, accessMode: ForkAccessMode) async throws -> UInt16 {
        let (volume, _) = try requireVolume()
        return try await client.openFork(
            volumeID: volume.volumeID,
            directoryID: currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: accessMode
        )
    }

    /// Write to an open fork. Returns the offset after the written bytes.
    public func writeFork(_ forkRefNum: UInt16, offset: Int32, data: Data) async throws -> Int32 {
        try await client.write(forkRefNum: forkRefNum, offset: offset, data: data)
    }

    public func closeFork(_ forkRefNum: UInt16) async throws {
        try await client.closeFork(forkRefNum)
    }

    // MARK: - File Operations

    /// Delete a file or directory
    public func delete(_ path: String, in directoryID: UInt32? = nil) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        try await client.delete(
            volumeID: volume.volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            path: path
        )
    }

    /// Create a directory
    public func createDirectory(_ path: String, in directoryID: UInt32? = nil) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        _ = try await client.createDirectory(
            volumeID: volume.volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            name: path
        )
    }

    /// Rename a file or directory
    public func rename(from oldPath: String, to newName: String, in directoryID: UInt32? = nil) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        try await client.rename(
            volumeID: volume.volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            oldPath: oldPath,
            newName: newName
        )
    }

    /// Creates the file `name` with `upload`, replacing an existing file only once
    /// the new one is complete.
    ///
    /// The new file is written under a temporary name in the same folder. The original is then renamed
    /// aside, the new file takes its name, and the original is deleted, so a dropped connection or a
    /// full volume never costs the only copy.
    /// - Parameters:
    ///   - name: The exact name in the folder `directoryID`; a "/" is part of it.
    ///   - upload: Creates a file in that same folder, under the name it is given.
    public func replaceFile(
        _ name: String,
        in directoryID: UInt32? = nil,
        upload: @Sendable (String) async throws -> Void
    ) async throws {
        // Someone may change the current folder during the upload.
        let directoryID = directoryID ?? currentDirectoryID
        guard let existing = try? await getFileInfo(name, in: directoryID) else {
            try Task.checkCancellation()
            try await upload(name)
            return
        }
        guard !existing.isDirectory else {
            throw AFPSessionError.isADirectory(name)
        }
        // Short enough for the 31-character limit of AFP long names.
        let token = UUID().uuidString.prefix(8)
        let temporaryName = "AfterTalk new \(token)"
        let backupName = "AfterTalk old \(token)"
        // What follows the upload runs in tasks of its own. This one may be cancelled, and then sends
        // nothing more: the temporary file would stay, or the original under its other name.
        do {
            try await upload(temporaryName)
            try Task.checkCancellation()
        } catch {
            await Task { [self] in try? await delete(temporaryName, in: directoryID) }.value
            throw error
        }
        try await Task { [self] in
            do {
                try await rename(from: name, to: backupName, in: directoryID)
            } catch {
                try? await delete(temporaryName, in: directoryID)
                throw error
            }
            do {
                try await rename(from: temporaryName, to: name, in: directoryID)
            } catch {
                try? await rename(from: backupName, to: name, in: directoryID)
                try? await delete(temporaryName, in: directoryID)
                throw error
            }
            do {
                try await delete(backupName, in: directoryID)
            } catch {
                logger.warning("Replaced '\(name)' but could not delete the previous copy '\(backupName)': \(error)")
            }
        }.value
    }

    /// The largest resource fork that ``writeDataFork`` keeps, because it holds it in memory.
    /// Real ones are far smaller.
    static let maxKeptResourceForkBytes: Int64 = 128 * 1024 * 1024

    /// Writes the data fork of a file, for callers that have only that. Replacing a file keeps its resource
    /// fork and Finder information, except for what is given, and its creation date if the server can set it.
    ///
    /// - Parameters:
    ///   - resourceFork: Replaces the resource fork.
    ///   - finderInfo: Replaces the Finder information, before `type` and `creator` are applied.
    ///   - newFileInfo: The Finder information of a file that did not exist.
    ///   - overwrite: Without it, an existing file is an error.
    /// - Returns: What the file has now.
    public func writeDataFork(
        _ dataFork: Data,
        to name: String,
        in directoryID: UInt32? = nil,
        resourceFork: Data? = nil,
        finderInfo: FinderInfo? = nil,
        type: ClassicMacFormats.FourCharCode? = nil,
        creator: ClassicMacFormats.FourCharCode? = nil,
        newFileInfo: FinderInfo? = nil,
        overwrite: Bool
    ) async throws -> (finderInfo: FinderInfo?, resourceForkLength: Int) {
        let (volume, _) = try requireVolume()
        let directoryID = directoryID ?? currentDirectoryID
        var existing: AFPFileInfo?
        if overwrite {
            do {
                existing = try await getFileInfo(name, in: directoryID)
            } catch let error as AFPError where error.isNotFound {
                // A new file. After any other error, what the file has is not known, so nothing is replaced.
            }
        }

        var info = finderInfo ?? (existing == nil ? newFileInfo : existing?.finderInfo)
        if type != nil || creator != nil {
            var changed = info ?? FinderInfo()
            if let type { changed.fileType = type }
            if let creator { changed.creator = creator }
            info = changed
        }
        var fork = resourceFork ?? Data()
        if resourceFork == nil, let existing, !existing.isDirectory, existing.resourceForkLength > 0 {
            guard existing.resourceForkLength <= Self.maxKeptResourceForkBytes else {
                throw AFPSessionError.resourceForkTooLarge(name, existing.resourceForkLength)
            }
            fork = try await Self.readWholeFork(
                client: client, volumeID: volume.volumeID, directoryID: directoryID, path: name,
                resourceFork: true, size: existing.resourceForkLength
            )
        }

        let (newInfo, newFork, creationDate) = (info, fork, existing?.creationDate)
        let write: @Sendable (String) async throws -> Void = { [self] target in
            try await upload(dataFork, resourceFork: newFork, finderInfo: newInfo, to: target, in: directoryID)
            if let creationDate {
                // The new contents matter more than the date, so a server that refuses it still gets them.
                do {
                    try await client.setFileDirParams(
                        volumeID: volume.volumeID, directoryID: directoryID, path: target, creationDate: creationDate
                    )
                } catch {
                    logger.warning("Could not keep the creation date of '\(name)': \(error)")
                }
            }
        }
        if existing != nil {
            try await replaceFile(name, in: directoryID, upload: write)
        } else {
            try await write(name)
        }
        return (newInfo, newFork.count)
    }

    /// Moves an item to another folder of the open volume, on the server (FPMoveAndRename;
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 13).
    public func move(
        _ name: String, from sourceDirectoryID: UInt32, to destinationDirectoryID: UInt32, as newName: String
    ) async throws {
        let (volume, _) = try requireVolume()
        try await client.moveAndRename(
            volumeID: volume.volumeID,
            sourceDirectoryID: sourceDirectoryID,
            destDirectoryID: destinationDirectoryID,
            sourcePath: name,
            newName: newName
        )
    }

    /// Sets the type and creator codes, and keeps the rest of the Finder information (label, flags and
    /// icon position; *Inside Macintosh: Macintosh Toolbox Essentials*, p. 7-47, `FInfo`).
    public func setTypeCreator(_ path: String, in directoryID: UInt32? = nil, type: String, creator: String) async throws {
        guard let volumeName = currentVolumeName, let volume = openVolumes[volumeName] else {
            throw AFPSessionError.noVolumeOpen
        }

        var info = try await getFileInfo(path, in: directoryID).finderInfo ?? FinderInfo()
        info.fileType = FourCharCode(type)
        info.creator = FourCharCode(creator)

        try await client.setFileDirParams(
            volumeID: volume.volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            path: path,
            finderInfo: info
        )
    }

    // MARK: - Public Accessors

    /// Access to the underlying AFP client for advanced operations
    /// (e.g., Desktop DB queries, icon fetching)
    public var afpClient: AFPClient {
        client
    }

    /// The current volume ID (nil if no volume is open)
    public var currentVolumeID: UInt16? {
        guard let name = currentVolumeName else { return nil }
        return openVolumes[name]?.volumeID
    }

    /// The current directory ID (2 = volume root)
    public var directoryID: UInt32 {
        currentDirectoryID
    }

    /// The currently active volume name
    public var volumeName: String? {
        currentVolumeName
    }

    /// Current working path as a string
    public var currentPathString: String {
        getCurrentPath()
    }

    // MARK: - Private Helpers

    /// Validate that a volume is open and return it
    private func requireVolume() throws -> (OpenVolume, String) {
        guard let name = currentVolumeName, let volume = openVolumes[name] else {
            throw AFPSessionError.noVolumeOpen
        }
        return (volume, name)
    }

    private func downloadFork(
        volumeID: UInt16,
        directoryID: UInt32?,
        path: String,
        resourceFork: Bool,
        size: Int64,
        totalSize: Int64,
        baseProgress: Int64,
        progress: (any ProgressHandler)?
    ) async throws -> Data {
        guard size > 0 else { return Data() }
        return try await Self.readWholeFork(
            client: client,
            volumeID: volumeID,
            directoryID: directoryID ?? currentDirectoryID,
            path: path,
            resourceFork: resourceFork,
            size: size
        ) { received in
            progress?.update(bytesTransferred: baseProgress + received, totalBytes: totalSize)
        }
    }

    /// Reads all `size` bytes of a fork, or throws.
    ///
    /// The server decides how much each FPRead returns, and an empty reply means that the fork ends
    /// there (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPRead). A fork that ends early is an error here:
    /// callers delete or replace files on the strength of this copy. `readExt` reaches past 2 GB
    /// with FPReadExt on AFP 3.0 and later.
    public static func readWholeFork(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        path: String,
        resourceFork: Bool,
        size: Int64,
        onProgress: ((Int64) -> Void)? = nil
    ) async throws -> Data {
        guard size > 0 else { return Data() }
        let data = try await readFork(
            client: client, volumeID: volumeID, directoryID: directoryID, path: path, resourceFork: resourceFork,
            range: 0..<size, onProgress: onProgress
        )
        guard data.count == size else {
            throw AFPSessionError.incompleteTransfer(path, expected: size, transferred: Int64(data.count))
        }
        return data
    }

    /// Reads `range` of a fork, up to where the fork ends.
    private static func readFork(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        path: String,
        resourceFork: Bool,
        range: Range<Int64>,
        onProgress: ((Int64) -> Void)? = nil
    ) async throws -> Data {
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .readOnly
        )
        do {
            // The size is the server's word, so nothing is reserved for it.
            var data = Data()
            var offset = range.lowerBound
            while offset < range.upperBound {
                let wanted = Int32(min(65536, range.upperBound - offset))
                let chunk = try await client.readExt(forkRefNum: forkRef, offset: offset, length: wanted)
                guard !chunk.isEmpty else { break }
                data.append(chunk)
                offset += Int64(chunk.count)
                onProgress?(Int64(data.count))
            }
            try? await client.closeFork(forkRef)
            return data
        } catch {
            try? await client.closeFork(forkRef)
            throw error
        }
    }

    private func uploadFork(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String,
        resourceFork: Bool,
        data: Data,
        totalSize: Int64,
        baseProgress: Int64,
        progress: (any ProgressHandler)?
    ) async throws {
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: .write
        )

        // Closed before this returns: a caller that deletes the file after a failed upload would
        // otherwise find it still open (`kFPFileBusy`, -5010).
        do {
            var offset = 0
            let chunkSize = max(1, min(AFPConstants.writeChunkSize, await client.maximumWriteSize))

            while offset < data.count {
                let start = data.index(data.startIndex, offsetBy: offset)
                let chunk = Data(data[start...].prefix(chunkSize))

                // A server may take less than it was sent (FPWrite returns the offset after the last
                // byte written); `writeExt` sends the rest again until all of the chunk is stored.
                _ = try await client.writeExt(forkRefNum: forkRef, offset: Int64(offset), data: chunk)

                offset += chunk.count
                progress?.update(
                    bytesTransferred: baseProgress + Int64(offset),
                    totalBytes: totalSize
                )
            }

            try await client.flushFork(forkRef)
        } catch {
            try? await client.closeFork(forkRef)
            throw error
        }
        try? await client.closeFork(forkRef)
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

/// Result from listing a directory
public struct ListDirectoryResult: Sendable {
    /// The items in the directory (or a single file if isSingleFile is true)
    public let items: [AFPFileInfo]

    /// The directory ID that was enumerated
    public let directoryID: UInt32

    /// True if the path resolved to a single file rather than a directory listing
    public let isSingleFile: Bool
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
    func failed(_ error: any Error)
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
    /// A fork ended before the length the server gave for it.
    case incompleteTransfer(String, expected: Int64, transferred: Int64)
    /// The resource fork of a file to overwrite is too large to be kept.
    case resourceForkTooLarge(String, Int64)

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
        case .incompleteTransfer(let path, let expected, let transferred):
            return "'\(path)' was not transferred completely: the server sent \(transferred) of \(expected) bytes."
        case .resourceForkTooLarge(let path, let size):
            return "'\(path)' was not replaced: its resource fork (\(size) bytes) is too large to be kept."
        }
    }
}
