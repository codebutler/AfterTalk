// AFPWebDAVBackend.swift
// WebDAVServer
//
// WebDAV backend that proxies to an AFP server
// Exposes all AFP volumes at the WebDAV root

import Foundation
import Logging
import AFPProtocol
import Utilities

/// Semaphore to limit concurrent AFP operations
/// Classic Mac AFP servers can't handle many simultaneous requests
private actor ConcurrencySemaphore {
    private let maxConcurrent: Int
    private var currentCount: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = maxConcurrent
    }

    func acquire() async {
        if currentCount < maxConcurrent {
            currentCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() async {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            currentCount -= 1
        }
    }

    /// Execute an operation with the semaphore held
    func withLock<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        do {
            let result = try await operation()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }
}

/// Parsed WebDAV path with volume information
private struct VolumePath {
    let volumeName: String?      // nil for root path
    let pathWithinVolume: String // path within the volume (empty for volume root)
    let isRoot: Bool             // true if this is the server root (list of volumes)
    let isVolumeRoot: Bool       // true if this is a volume root

    init(_ webdavPath: String) {
        let p = WebDAVPath(webdavPath)
        let afpPath = p.afpPath

        // Split path into components
        let components = afpPath.split(separator: "/").map(String.init)

        if components.isEmpty {
            // Root path - list of volumes
            self.volumeName = nil
            self.pathWithinVolume = ""
            self.isRoot = true
            self.isVolumeRoot = false
        } else {
            // First component is volume name
            self.volumeName = components[0]
            self.pathWithinVolume = components.dropFirst().joined(separator: "/")
            self.isRoot = false
            self.isVolumeRoot = components.count == 1
        }
    }
}

/// WebDAV backend that proxies operations to an AFP server
/// Exposes all AFP volumes at the WebDAV root
public actor AFPWebDAVBackend: WebDAVBackend {
    private let logger = Logger(label: "com.classicshare.webdav.afp")

    private let client: AFPClient
    private var isConnected = false

    /// Read-only mode: when true, write operations return forbidden
    private let readOnly: Bool

    // Limit concurrent AFP operations (Classic Mac servers can't handle many)
    private let semaphore = ConcurrencySemaphore(maxConcurrent: 2)

    // Track open volumes: volume name -> volume ID
    private var openVolumes: [String: UInt16] = [:]

    // Cache directory paths to their node IDs to avoid repeated lookups
    // Key format: "VolumeName/path/to/dir"
    private var dirIDCache: [String: UInt32] = [:]

    // Credentials used for the current session (for validation on subsequent requests)
    private var authenticatedUsername: String?
    private var authenticatedPassword: String?

    public init(client: AFPClient, readOnly: Bool = false) {
        self.client = client
        self.readOnly = readOnly
    }

    /// Check if the backend is connected
    public var connected: Bool {
        isConnected
    }

    /// Connect to the AFP server and authenticate (volumes opened on demand)
    public func connect(username: String?, password: String?) async throws {
        try await client.connect()

        if let username = username, let password = password {
            try await client.login(username: username, password: password)
        } else {
            try await client.loginGuest()
        }

        if readOnly {
            await client.setReadOnly(true)
        }

        isConnected = true
        authenticatedUsername = username
        authenticatedPassword = password
        logger.info("Connected to AFP server\(readOnly ? " [read-only]" : "")")
    }

    /// Open a volume if not already open, returns volume ID
    private func ensureVolumeOpen(_ volumeName: String) async throws -> UInt16 {
        if let volumeID = openVolumes[volumeName] {
            return volumeID
        }

        let volumeID = try await client.openVolume(name: volumeName)
        openVolumes[volumeName] = volumeID
        logger.debug("Opened volume '\(volumeName)' (ID: \(volumeID))")
        return volumeID
    }

    /// Get list of available volumes
    private func getVolumeList() async throws -> [(name: String, hasPassword: Bool)] {
        return try await client.getVolumes()
    }

    /// Ensure connected with the given credentials (for WebDAV HTTP Basic Auth)
    /// Returns true if authenticated successfully, throws if credentials are invalid
    public func ensureConnected(username: String, password: String) async throws {
        if isConnected {
            // Already connected - validate credentials match
            guard authenticatedUsername == username && authenticatedPassword == password else {
                logger.warning("Credential mismatch for user '\(username)' (connected as '\(authenticatedUsername ?? "guest")')")
                throw WebDAVError.unauthorized
            }
            return
        }

        // Not connected yet - connect with provided credentials
        try await connect(username: username, password: password)
    }

    // MARK: - WebDAVBackend Protocol

    public func getInfo(path: String) async throws -> WebDAVFileInfo {
        try await semaphore.withLock { [self] in
            let vp = VolumePath(path)

            // Root path - return info about the server root
            if vp.isRoot {
                return WebDAVFileInfo(
                    href: path,
                    displayName: "",
                    isDirectory: true,
                    size: 0,
                    modificationDate: Date(),
                    creationDate: Date(),
                    etag: "root"
                )
            }

            guard let volumeName = vp.volumeName else {
                throw WebDAVError.notFound
            }

            // Volume root
            if vp.isVolumeRoot {
                return WebDAVFileInfo(
                    href: path,
                    displayName: volumeName,
                    isDirectory: true,
                    size: 0,
                    modificationDate: Date(),
                    creationDate: Date(),
                    etag: "vol-\(volumeName)"
                )
            }

            let volumeID = try await ensureVolumeOpen(volumeName)

            let p = WebDAVPath(path)
            if p.isAppleDouble {
                // Get real file's info, return synthetic AppleDouble info
                let realVP = VolumePath(p.realFilePath)
                guard let realVolName = realVP.volumeName else {
                    throw WebDAVError.notFound
                }
                let realVolID = try await ensureVolumeOpen(realVolName)
                let (dirID, filename) = try await resolvePath(realVP.pathWithinVolume, volumeName: realVolName)
                let info = try await client.getFileDirParams(volumeID: realVolID, directoryID: dirID, path: filename)

                guard info.resourceForkLength > 0 || info.finderInfo != nil else {
                    throw WebDAVError.notFound
                }

                return synthesizeAppleDoubleInfo(from: info, href: path)
            }

            let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            return mapAFPToWebDAV(info, href: path)
        }
    }

    public func readFile(path: String) async throws -> Data {
        try await semaphore.withLock { [self] in
            let p = WebDAVPath(path)
            let vp = VolumePath(path)

            guard let volumeName = vp.volumeName else {
                throw WebDAVError.badRequest // Can't read root
            }

            let volumeID = try await ensureVolumeOpen(volumeName)

            // Handle AppleDouble request (._filename)
            if p.isAppleDouble {
                let realVP = VolumePath(p.realFilePath)
                guard let realVolName = realVP.volumeName else {
                    throw WebDAVError.notFound
                }
                return try await readAppleDouble(volumeName: realVolName, afpPath: realVP.pathWithinVolume)
            }

            logger.debug("readFile: webdav='\(path)' volume='\(volumeName)' path='\(vp.pathWithinVolume)'")

            let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

            guard !info.isDirectory else {
                throw WebDAVError.badRequest
            }

            // Open data fork, read, close
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                resourceFork: false,
                accessMode: .read
            )

            // Read in chunks
            var data = Data()
            var offset: UInt64 = 0
            let chunkSize: UInt32 = 4096
            let fileSize = UInt64(info.dataForkLength)

            while offset < fileSize {
                let remaining = fileSize - offset
                let requestSize = min(UInt64(chunkSize), remaining)
                let chunk = try await client.read(forkRefNum: forkRef, offset: Int32(truncatingIfNeeded: offset), length: Int32(requestSize))
                if chunk.isEmpty { break }
                data.append(chunk)
                offset += UInt64(chunk.count)
            }

            try? await client.closeFork(forkRef)
            return data
        }
    }

    public func writeFile(path: String, data: Data) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }

        return try await semaphore.withLock { [self] in
            let p = WebDAVPath(path)
            let vp = VolumePath(path)

            guard let volumeName = vp.volumeName else {
                throw WebDAVError.forbidden // Can't write to root
            }

            let volumeID = try await ensureVolumeOpen(volumeName)

            // Handle AppleDouble write (._filename)
            if p.isAppleDouble {
                let realVP = VolumePath(p.realFilePath)
                guard let realVolName = realVP.volumeName else {
                    throw WebDAVError.notFound
                }
                try await writeAppleDouble(volumeName: realVolName, afpPath: realVP.pathWithinVolume, data: data)
                return true
            }

            // Resolve path to (dirID, filename)
            let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)

            // Check if file exists
            var created = false
            do {
                _ = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            } catch {
                // File doesn't exist, create it
                try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
                created = true
            }

            // Open data fork for write
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                resourceFork: false,
                accessMode: .write
            )

            // Write in chunks
            var offset: UInt64 = 0
            let chunkSize = 65536

            while offset < data.count {
                let end = min(Int(offset) + chunkSize, data.count)
                let chunk = data[Int(offset)..<end]
                _ = try await client.write(forkRefNum: forkRef, offset: Int32(truncatingIfNeeded: offset), data: Data(chunk))
                offset = UInt64(end)
            }

            try? await client.closeFork(forkRef)
            return created
        }
    }

    public func delete(path: String) async throws {
        guard !readOnly else { throw WebDAVError.forbidden }

        try await semaphore.withLock { [self] in
            let vp = VolumePath(path)

            guard let volumeName = vp.volumeName, !vp.isVolumeRoot else {
                throw WebDAVError.forbidden // Can't delete volumes
            }

            let volumeID = try await ensureVolumeOpen(volumeName)
            let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
            try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
        }
    }

    public func createDirectory(path: String) async throws {
        guard !readOnly else { throw WebDAVError.forbidden }

        try await semaphore.withLock { [self] in
            let vp = VolumePath(path)

            guard let volumeName = vp.volumeName, !vp.isVolumeRoot else {
                throw WebDAVError.forbidden // Can't create at root level
            }

            let volumeID = try await ensureVolumeOpen(volumeName)
            let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
            _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
        }
    }

    public func createDirectoryIfNotExists(path: String, overwrite: Bool) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }

        return try await semaphore.withLock { [self] in
            let vp = VolumePath(path)

            guard let volumeName = vp.volumeName, !vp.isVolumeRoot else {
                throw WebDAVError.forbidden // Can't create at root level
            }

            let volumeID = try await ensureVolumeOpen(volumeName)
            let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)

            // Check if it exists
            do {
                let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                if info.isDirectory {
                    // Already a directory - success, but not created
                    return false
                } else if overwrite {
                    // It's a file and overwrite is enabled - delete it and create directory
                    try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
                    _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
                    return false  // Replaced, not created
                } else {
                    throw WebDAVError.preconditionFailed
                }
            } catch let error as AFPError {
                // If not found, create it
                if case .afpError(let code, _) = error, code == -5018 || code == -5019 {
                    _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
                    return true  // Created
                }
                throw error
            }
        }
    }

    public func copy(from: String, to: String, overwrite: Bool) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }

        // AFP doesn't have a native copy operation
        // We need to read the file and write it to the new location
        let data = try await readFile(path: from)
        return try await writeFile(path: to, data: data)
    }

    public func move(from: String, to: String, overwrite: Bool) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }

        let fromVP = VolumePath(from)
        let toVP = VolumePath(to)

        // Can't move volumes
        guard let fromVolume = fromVP.volumeName, !fromVP.isVolumeRoot,
              let toVolume = toVP.volumeName, !toVP.isVolumeRoot else {
            throw WebDAVError.forbidden
        }

        // Cross-volume moves need copy + delete
        if fromVolume != toVolume {
            let created = try await copy(from: from, to: to, overwrite: overwrite)
            try await delete(path: from)
            return created
        }

        // Same volume - check if same directory for rename
        let fromPath = WebDAVPath(from)
        let toPath = WebDAVPath(to)
        let fromDir = fromPath.parentComponents.joined(separator: "/")
        let toDir = toPath.parentComponents.joined(separator: "/")

        if fromDir == toDir {
            // Same directory - use rename
            return try await semaphore.withLock { [self] in
                let volumeID = try await ensureVolumeOpen(fromVolume)
                let newName = toPath.fileName

                // Check if destination exists
                var created = true
                if overwrite {
                    do {
                        let (toDirID, toFilename) = try await resolvePath(toVP.pathWithinVolume, volumeName: toVolume)
                        _ = try await client.getFileDirParams(volumeID: volumeID, directoryID: toDirID, path: toFilename)
                        // Exists, delete it
                        try await client.delete(volumeID: volumeID, directoryID: toDirID, path: toFilename)
                        created = false
                    } catch {
                        // Doesn't exist, that's fine
                    }
                }

                let (fromDirID, fromFilename) = try await resolvePath(fromVP.pathWithinVolume, volumeName: fromVolume)
                try await client.rename(volumeID: volumeID, directoryID: fromDirID, oldPath: fromFilename, newName: newName)
                return created
            }
        } else {
            // Cross-directory move within same volume - copy then delete
            let created = try await copy(from: from, to: to, overwrite: overwrite)
            try await delete(path: from)
            return created
        }
    }

    public func listProperties(path: String, depth: Int) async throws -> [WebDAVFileInfo] {
        try await semaphore.withLock { [self] in
            let vp = VolumePath(path)

            // Root path - list volumes
            if vp.isRoot {
                var results: [WebDAVFileInfo] = []

                // Add root itself
                results.append(WebDAVFileInfo(
                    href: path,
                    displayName: "",
                    isDirectory: true,
                    size: 0,
                    modificationDate: Date(),
                    creationDate: Date(),
                    etag: "root"
                ))

                // If depth > 0, list volumes
                if depth > 0 {
                    let volumes = try await getVolumeList()
                    for volume in volumes {
                        let volumeHref = path.hasSuffix("/") ? "\(path)\(volume.name)" : "\(path)/\(volume.name)"
                        results.append(WebDAVFileInfo(
                            href: volumeHref,
                            displayName: volume.name,
                            isDirectory: true,
                            size: 0,
                            modificationDate: Date(),
                            creationDate: Date(),
                            etag: "vol-\(volume.name)"
                        ))
                    }
                }

                return results
            }

            guard let volumeName = vp.volumeName else {
                throw WebDAVError.notFound
            }

            let volumeID = try await ensureVolumeOpen(volumeName)

            // Volume root
            if vp.isVolumeRoot {
                var results: [WebDAVFileInfo] = []

                // Add volume itself
                results.append(WebDAVFileInfo(
                    href: path,
                    displayName: volumeName,
                    isDirectory: true,
                    size: 0,
                    modificationDate: Date(),
                    creationDate: Date(),
                    etag: "vol-\(volumeName)"
                ))

                // If depth > 0, list volume contents
                if depth > 0 {
                    let children = try await client.enumerate(volumeID: volumeID, directoryID: 2) // 2 = root dir
                    for child in children {
                        let cleanName = sanitizeFilename(child.name)
                        let childHref = path.hasSuffix("/") ? "\(path)\(cleanName)" : "\(path)/\(cleanName)"
                        results.append(mapAFPToWebDAV(child, href: childHref))

                        // Add AppleDouble entry if file has resource fork or finder info
                        if !child.isDirectory && (child.resourceForkLength > 0 || child.finderInfo != nil) {
                            let adHref = path.hasSuffix("/") ? "\(path)._\(cleanName)" : "\(path)/._\(cleanName)"
                            results.append(synthesizeAppleDoubleInfo(from: child, href: adHref))
                        }
                    }
                }

                return results
            }

            // Path within volume
            let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            var results = [mapAFPToWebDAV(info, href: path)]

            // If depth > 0 and it's a directory, list children
            if depth > 0 && info.isDirectory {
                let children = try await client.enumerate(volumeID: volumeID, directoryID: info.nodeID)

                for child in children {
                    let cleanName = sanitizeFilename(child.name)
                    let childHref = path.hasSuffix("/") ? "\(path)\(cleanName)" : "\(path)/\(cleanName)"
                    results.append(mapAFPToWebDAV(child, href: childHref))

                    // Add AppleDouble entry if file has resource fork or finder info
                    if !child.isDirectory && (child.resourceForkLength > 0 || child.finderInfo != nil) {
                        let adHref = path.hasSuffix("/") ? "\(path)._\(cleanName)" : "\(path)/._\(cleanName)"
                        results.append(synthesizeAppleDoubleInfo(from: child, href: adHref))
                    }
                }
            }

            return results
        }
    }

    // MARK: - AppleDouble Support

    private func readAppleDouble(volumeName: String, afpPath: String) async throws -> Data {
        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(afpPath, volumeName: volumeName)

        // Get FinderInfo and resource fork
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        // Read resource fork if present
        var resourceFork = Data()
        if info.resourceForkLength > 0 {
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                resourceFork: true,
                accessMode: .read
            )

            defer {
                Task { try? await client.closeFork(forkRef) }
            }

            var offset: UInt64 = 0
            let chunkSize: UInt32 = 4096
            let forkSize = UInt64(info.resourceForkLength)

            while offset < forkSize {
                let remaining = forkSize - offset
                let requestSize = min(UInt64(chunkSize), remaining)
                let chunk = try await client.read(forkRefNum: forkRef, offset: Int32(truncatingIfNeeded: offset), length: Int32(requestSize))
                if chunk.isEmpty { break }
                resourceFork.append(chunk)
                offset += UInt64(chunk.count)
            }
        }

        // Build AppleDouble file
        return AppleDouble.build(finderInfo: info.finderInfo?.data, resourceFork: resourceFork)
    }

    private func writeAppleDouble(volumeName: String, afpPath: String, data: Data) async throws {
        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(afpPath, volumeName: volumeName)

        // Parse AppleDouble
        guard let parsed = AppleDouble.parse(data) else {
            logger.warning("Invalid AppleDouble data for \(volumeName)/\(afpPath)")
            return
        }

        // Write FinderInfo if present (via SetFileDirParams)
        if let finderInfo = parsed.finderInfo, finderInfo.count >= 16 {
            // TODO: Implement SetFileDirParams to set FinderInfo
            logger.debug("Would set FinderInfo for \(volumeName)/\(afpPath)")
        }

        // Write resource fork if present
        if let resourceFork = parsed.resourceFork, !resourceFork.isEmpty {
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                resourceFork: true,
                accessMode: .write
            )

            defer {
                Task { try? await client.closeFork(forkRef) }
            }

            var offset: UInt64 = 0
            let chunkSize = 65536

            while offset < resourceFork.count {
                let end = min(Int(offset) + chunkSize, resourceFork.count)
                let chunk = resourceFork[Int(offset)..<end]
                _ = try await client.write(forkRefNum: forkRef, offset: Int32(truncatingIfNeeded: offset), data: Data(chunk))
                offset = UInt64(end)
            }
        }
    }

    /// Synthesize WebDAVFileInfo for an AppleDouble entry
    private nonisolated func synthesizeAppleDoubleInfo(from info: AFPFileInfo, href: String) -> WebDAVFileInfo {
        let finderInfoSize = info.finderInfo?.data.count ?? 32
        let size = AppleDouble.calculatedSize(
            finderInfoLength: finderInfoSize,
            resourceForkLength: info.resourceForkLength
        )

        let modDate = info.modificationDate ?? Date()
        let createDate = info.creationDate ?? Date()

        return WebDAVFileInfo(
            href: href,
            displayName: "._\(sanitizeFilename(info.name))",
            isDirectory: false,
            size: UInt64(size),
            modificationDate: modDate,
            creationDate: createDate,
            etag: "\(info.nodeID)-ad-\(Int(modDate.timeIntervalSince1970))"
        )
    }

    // MARK: - Helpers

    /// Resolve a multi-component path to (directoryID, filename)
    /// AFP doesn't support multi-component paths directly, so we traverse directory by directory
    /// Uses a cache to avoid repeated directory lookups
    private func resolvePath(_ path: String, volumeName: String) async throws -> (directoryID: UInt32, filename: String) {
        let volumeID = try await ensureVolumeOpen(volumeName)

        if path.isEmpty {
            return (2, "")  // Root directory
        }

        let components = path.split(separator: "/").map(String.init)
        if components.isEmpty {
            return (2, "")
        }

        if components.count == 1 {
            // Single component - look up from root
            return (2, components[0])
        }

        // Build the parent path (everything except the last component)
        let parentComponents = Array(components.dropLast())
        let parentPath = parentComponents.joined(separator: "/")
        let cacheKey = "\(volumeName)/\(parentPath)"

        // Check cache first
        if let cachedDirID = dirIDCache[cacheKey] {
            return (cachedDirID, components[components.count - 1])
        }

        // Multiple components - traverse to parent directory
        var currentDirID: UInt32 = 2  // Start at root
        var pathSoFar = ""

        for i in 0..<parentComponents.count {
            let component = parentComponents[i]
            pathSoFar = pathSoFar.isEmpty ? component : "\(pathSoFar)/\(component)"
            let intermediateCacheKey = "\(volumeName)/\(pathSoFar)"

            // Check cache for this intermediate path
            if let cachedID = dirIDCache[intermediateCacheKey] {
                currentDirID = cachedID
                continue
            }

            // Look up this directory
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: currentDirID, path: component)
            guard info.isDirectory else {
                throw WebDAVError.notFound
            }
            currentDirID = info.nodeID

            // Cache this directory
            dirIDCache[intermediateCacheKey] = currentDirID
        }

        return (currentDirID, components[components.count - 1])
    }

    private nonisolated func mapAFPToWebDAV(_ info: AFPFileInfo, href: String) -> WebDAVFileInfo {
        let modDate = info.modificationDate ?? Date()
        let createDate = info.creationDate ?? Date()
        // Strip control characters from name (AFP sometimes returns invisible sort-order chars)
        let cleanName = sanitizeFilename(info.name)
        return WebDAVFileInfo(
            href: href,
            displayName: cleanName,
            isDirectory: info.isDirectory,
            size: UInt64(info.dataForkLength),
            modificationDate: modDate,
            creationDate: createDate,
            etag: "\(info.nodeID)-\(Int(modDate.timeIntervalSince1970))"
        )
    }

    /// Strip control characters (0x00-0x1F, 0x7F) from filename
    /// HFS sometimes embeds invisible sort-order characters
    private nonisolated func sanitizeFilename(_ name: String) -> String {
        name.filter { char in
            guard let scalar = char.unicodeScalars.first else { return true }
            let value = scalar.value
            return value >= 0x20 && value != 0x7F
        }
    }
}
