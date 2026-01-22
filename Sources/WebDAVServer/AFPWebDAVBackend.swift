// AFPWebDAVBackend.swift
// WebDAVServer
//
// WebDAV backend that proxies to an AFP server
// Exposes all AFP volumes at the WebDAV root

import Foundation
import Logging
import AFPProtocol
import Shared
import Utilities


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

    // Semaphore state to limit concurrent AFP operations
    // Classic Mac servers are slow and can't handle multiple simultaneous requests
    private let maxConcurrentAFP: Int = 1
    private var currentAFPCount: Int = 0
    private var afpWaiters: [CheckedContinuation<Void, Never>] = []

    // Track open volumes: volume name -> volume ID
    private var openVolumes: [String: UInt16] = [:]

    // Cache directory paths to their node IDs to avoid repeated lookups
    // Key format: "VolumeName/path/to/dir"
    private var dirIDCache: [String: UInt32] = [:]

    // Cache directory listings to avoid repeated AFP enumerate calls
    // Key: "volumeID:directoryID", Value: (entries, timestamp)
    private var listingCache: [String: (entries: [AFPFileInfo], timestamp: Date)] = [:]
    private let listingCacheTTL: TimeInterval = 30  // 30 seconds

    // Cache file metadata status to avoid repeated AFP lookups for AppleDouble
    // Key: "volumeName/path", Value: (hasMetadata, timestamp)
    // hasMetadata = true if file has non-empty FinderInfo or resource fork
    private var metadataCache: [String: (hasMetadata: Bool, info: AFPFileInfo?, timestamp: Date)] = [:]
    private let metadataCacheTTL: TimeInterval = 30  // 30 seconds

    // Credentials used for the current session (for validation on subsequent requests)
    private var authenticatedUsername: String?
    private var authenticatedPassword: String?

    public init(client: AFPClient, readOnly: Bool = false) {
        self.client = client
        self.readOnly = readOnly
    }

    // MARK: - AFP Concurrency Limiting

    /// Acquire the AFP semaphore (wait if at max concurrent operations)
    private func acquireAFP() async {
        if currentAFPCount < maxConcurrentAFP {
            currentAFPCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            afpWaiters.append(continuation)
        }
    }

    /// Release the AFP semaphore
    private func releaseAFP() {
        if let next = afpWaiters.first {
            afpWaiters.removeFirst()
            next.resume()
        } else {
            currentAFPCount -= 1
        }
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
        let vp = VolumePath(path)

        // Root path - return info about the server root (no AFP call needed)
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

        // Volume root (no AFP call needed)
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

        let p = WebDAVPath(path)
        if p.isAppleDouble {
            // Get real file's info, return synthetic AppleDouble info
            let realVP = VolumePath(p.realFilePath)
            guard let realVolName = realVP.volumeName else {
                throw WebDAVError.notFound
            }

            // Check metadata cache first (populated by directory listings) - no semaphore needed
            if let cached = checkMetadataCache(volumeName: realVolName, path: realVP.pathWithinVolume) {
                if !cached.hasMetadata {
                    logger.debug("AppleDouble getInfo for \(path): cache hit, no metadata")
                    throw WebDAVError.notFound
                }
                if let info = cached.info {
                    logger.debug("AppleDouble getInfo for \(path): cache hit, has metadata")
                    return synthesizeAppleDoubleInfo(from: info, href: path)
                }
            }

            // Cache miss - do AFP lookup with semaphore
            await acquireAFP()
            defer { releaseAFP() }

            let realVolID = try await ensureVolumeOpen(realVolName)
            let (dirID, resolvedFilename) = try await resolvePath(realVP.pathWithinVolume, volumeName: realVolName)
            let info = try await client.getFileDirParams(volumeID: realVolID, directoryID: dirID, path: resolvedFilename)

            // If file has no metadata, return 404 (consistent with readFile)
            if !hasMetadata(info) {
                logger.debug("AppleDouble getInfo for \(path): file has no metadata, returning 404")
                throw WebDAVError.notFound
            }

            return synthesizeAppleDoubleInfo(from: info, href: path)
        }

        // Regular file/directory - do AFP lookup with semaphore
        await acquireAFP()
        defer { releaseAFP() }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        return mapAFPToWebDAV(info, href: path)
    }

    public func readFile(path: String) async throws -> Data {
        await acquireAFP()
        defer { releaseAFP() }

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
            // Return 404 if real file doesn't exist or has no metadata
            // This triggers macOS to PUT the AppleDouble
            // (PROPFIND returns placeholder so macOS knows the path is valid)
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
        let chunkSize = AFPConstants.readChunkSize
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

    public func readFileRange(path: String, start: Int, end: Int) async throws -> Data {
        await acquireAFP()
        defer { releaseAFP() }

        let p = WebDAVPath(path)
        let vp = VolumePath(path)

        guard let volumeName = vp.volumeName else {
            throw WebDAVError.badRequest
        }

        let volumeID = try await ensureVolumeOpen(volumeName)

        // AppleDouble files - read full content and slice (AppleDouble is small)
        if p.isAppleDouble {
            let realVP = VolumePath(p.realFilePath)
            guard let realVolName = realVP.volumeName else {
                throw WebDAVError.notFound
            }
            // Return 404 if real file doesn't exist (consistent with readFile)
            let data = try await readAppleDouble(volumeName: realVolName, afpPath: realVP.pathWithinVolume)
            guard start < data.count else { return Data() }
            let actualEnd = min(end, data.count - 1)
            return data[start...actualEnd]
        }

        logger.debug("readFileRange: path='\(path)' start=\(start) end=\(end)")

        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        guard !info.isDirectory else {
            throw WebDAVError.badRequest
        }

        let fileSize = Int(info.dataForkLength)
        guard start < fileSize else { return Data() }
        let actualEnd = min(end, fileSize - 1)
        let bytesToRead = actualEnd - start + 1

        // Open data fork
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: dirID,
            path: filename,
            resourceFork: false,
            accessMode: .read
        )

        // Read only the requested range in chunks
        var data = Data()
        data.reserveCapacity(bytesToRead)
        var offset = start
        let chunkSize = AFPConstants.readChunkSize

        while offset <= actualEnd {
            let remaining = actualEnd - offset + 1
            let requestSize = min(chunkSize, remaining)
            let chunk = try await client.read(forkRefNum: forkRef, offset: Int32(offset), length: Int32(requestSize))
            if chunk.isEmpty { break }
            data.append(chunk)
            offset += chunk.count
        }

        try? await client.closeFork(forkRef)
        return data
    }

    public func writeFile(path: String, data: Data) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }

        await acquireAFP()
        defer { releaseAFP() }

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

        // Write in chunks - use small chunks for Classic Mac compatibility
        // Mac OS 9 Personal File Sharing has very limited buffer
        var offset: UInt64 = 0
        let chunkSize = AFPConstants.writeChunkSize

        while offset < data.count {
            let end = min(Int(offset) + chunkSize, data.count)
            let chunk = data[Int(offset)..<end]
            _ = try await client.write(forkRefNum: forkRef, offset: Int32(truncatingIfNeeded: offset), data: Data(chunk))
            offset = UInt64(end)
        }

        // Flush before closing
        try? await client.flushFork(forkRef)
        try? await client.closeFork(forkRef)
        return created
    }

    public func delete(path: String) async throws {
        guard !readOnly else { throw WebDAVError.forbidden }

        await acquireAFP()
        defer { releaseAFP() }

        let vp = VolumePath(path)

        guard let volumeName = vp.volumeName, !vp.isVolumeRoot else {
            throw WebDAVError.forbidden // Can't delete volumes
        }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
    }

    public func createDirectory(path: String) async throws {
        guard !readOnly else { throw WebDAVError.forbidden }

        await acquireAFP()
        defer { releaseAFP() }

        let vp = VolumePath(path)

        guard let volumeName = vp.volumeName, !vp.isVolumeRoot else {
            throw WebDAVError.forbidden // Can't create at root level
        }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
    }

    public func createDirectoryIfNotExists(path: String, overwrite: Bool) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }

        await acquireAFP()
        defer { releaseAFP() }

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
            await acquireAFP()
            defer { releaseAFP() }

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
        } else {
            // Cross-directory move within same volume - copy then delete
            let created = try await copy(from: from, to: to, overwrite: overwrite)
            try await delete(path: from)
            return created
        }
    }

    public func listProperties(path: String, depth: Int) async throws -> [WebDAVFileInfo] {
        await acquireAFP()
        defer { releaseAFP() }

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
                let children = try await cachedEnumerate(volumeID: volumeID, directoryID: 2) // 2 = root dir
                // Populate metadata cache from listing (avoids AFP lookups for AppleDouble requests)
                updateMetadataCacheFromListing(volumeName: volumeName, parentPath: "", entries: children)
                for child in children {
                    let cleanName = sanitizeFilename(child.name)
                    let childHref = path.hasSuffix("/") ? "\(path)\(cleanName)" : "\(path)/\(cleanName)"
                    results.append(mapAFPToWebDAV(child, href: childHref))
                    // Note: Do NOT list AppleDouble (._*) files here
                    // Finder expects to probe for them separately and gets confused if they're listed
                }
            }

            return results
        }

        // Handle AppleDouble paths (._filename)
        let p = WebDAVPath(path)
        if p.isAppleDouble {
            let realVP = VolumePath(p.realFilePath)

            // Do AFP lookup
            let (dirID, resolvedFilename) = try await resolvePath(realVP.pathWithinVolume, volumeName: volumeName)
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: resolvedFilename)

            if !hasMetadata(info) {
                throw WebDAVError.notFound
            }

            return [synthesizeAppleDoubleInfo(from: info, href: path)]
        }

        // Path within volume
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        var results = [mapAFPToWebDAV(info, href: path)]

        // If depth > 0 and it's a directory, list children
        if depth > 0 && info.isDirectory {
            let children = try await cachedEnumerate(volumeID: volumeID, directoryID: info.nodeID)
            // Populate metadata cache from listing (avoids AFP lookups for AppleDouble requests)
            updateMetadataCacheFromListing(volumeName: volumeName, parentPath: vp.pathWithinVolume, entries: children)

            for child in children {
                let cleanName = sanitizeFilename(child.name)
                let childHref = path.hasSuffix("/") ? "\(path)\(cleanName)" : "\(path)/\(cleanName)"
                results.append(mapAFPToWebDAV(child, href: childHref))
                // Note: Do NOT list AppleDouble (._*) files here
                // Finder expects to probe for them separately and gets confused if they're listed
            }
        }

        return results
    }

    // MARK: - AppleDouble Support

    private func readAppleDouble(volumeName: String, afpPath: String) async throws -> Data {
        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(afpPath, volumeName: volumeName)

        // Get FinderInfo and resource fork
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        // If file has no metadata, return 404 (so macOS will PUT to create it)
        let hasFinderInfo = info.finderInfo != nil && !info.finderInfo!.data.allSatisfy { $0 == 0 }
        let hasResourceFork = info.resourceForkLength > 0
        if !hasFinderInfo && !hasResourceFork {
            logger.debug("AppleDouble read for \(afpPath): file has no metadata, returning 404")
            throw WebDAVError.notFound
        }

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
            let chunkSize = AFPConstants.readChunkSize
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

        // Create the file if it doesn't exist yet
        // (macOS sends AppleDouble PUT before data fork PUT)
        do {
            _ = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        } catch let error as AFPError {
            // Only create file for "object not found" errors (-5018, -5019)
            if case .afpError(let code, _) = error, code == -5018 || code == -5019 {
                logger.info("Creating file \(afpPath) for AppleDouble write (file didn't exist)")
                try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
            } else {
                throw error
            }
        }

        // Parse AppleDouble
        // Debug: log first 30 bytes to see what we're getting
        let headerBytes = data.prefix(30)
        logger.info("AppleDouble raw header (\(data.count) bytes total): \(headerBytes.map { String(format: "%02x", $0) }.joined(separator: " "))")

        guard let parsed = AppleDouble.parse(data) else {
            logger.warning("Invalid AppleDouble data for \(volumeName)/\(afpPath)")
            return
        }

        logger.info("WriteAppleDouble for \(afpPath): finderInfo=\(parsed.finderInfo?.count ?? 0) bytes, resourceFork=\(parsed.resourceFork?.count ?? 0) bytes")

        // Write FinderInfo if present (via SetFileDirParams)
        // macOS AppleDouble entry 9 can contain more than just FinderInfo (all xattrs),
        // but only the first 32 bytes are the actual FinderInfo
        if let finderInfoData = parsed.finderInfo, finderInfoData.count >= 32 {
            let first32 = finderInfoData.prefix(32)
            logger.info("FinderInfo hex: \(first32.map { String(format: "%02x", $0) }.joined(separator: " "))")
            let finderInfo = FinderInfo(data: Data(first32))
            try await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                finderInfo: finderInfo
            )
            logger.debug("Set FinderInfo for \(volumeName)/\(afpPath): type=\(finderInfo.fileType), creator=\(finderInfo.creator)")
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

            // Write in small chunks for Classic Mac compatibility
            var offset: UInt64 = 0
            let chunkSize = AFPConstants.writeChunkSize

            while offset < resourceFork.count {
                let end = min(Int(offset) + chunkSize, resourceFork.count)
                let chunk = resourceFork[Int(offset)..<end]
                _ = try await client.write(forkRefNum: forkRef, offset: Int32(truncatingIfNeeded: offset), data: Data(chunk))
                offset = UInt64(end)
            }

            // Flush and close
            try? await client.flushFork(forkRef)
            try? await client.closeFork(forkRef)
        }
    }

    // MARK: - Apple Extended Attributes

    public func getAppleExtendedAttribute(path: String, name: String) async throws -> Data? {
        await acquireAFP()
        defer { releaseAFP() }

        let vp = VolumePath(path)

        guard let volumeName = vp.volumeName, !vp.isRoot, !vp.isVolumeRoot else {
            return nil
        }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        switch name {
        case "com.apple.FinderInfo":
            return info.finderInfo?.data

        case "com.apple.ResourceFork":
            guard info.resourceForkLength > 0 else { return nil }
            // Read the resource fork
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                resourceFork: true,
                accessMode: .read
            )

            var resourceFork = Data()
            var offset: UInt64 = 0
            let chunkSize = AFPConstants.readChunkSize
            let forkSize = UInt64(info.resourceForkLength)

            while offset < forkSize {
                let remaining = forkSize - offset
                let requestSize = min(UInt64(chunkSize), remaining)
                let chunk = try await client.read(forkRefNum: forkRef, offset: Int32(truncatingIfNeeded: offset), length: Int32(requestSize))
                if chunk.isEmpty { break }
                resourceFork.append(chunk)
                offset += UInt64(chunk.count)
            }

            try? await client.closeFork(forkRef)
            return resourceFork

        default:
            return nil
        }
    }

    public func setAppleExtendedAttribute(path: String, name: String, value: Data) async throws {
        guard !readOnly else { throw WebDAVError.forbidden }

        await acquireAFP()
        defer { releaseAFP() }

        let vp = VolumePath(path)

        guard let volumeName = vp.volumeName, !vp.isRoot, !vp.isVolumeRoot else {
            throw WebDAVError.forbidden
        }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)

        switch name {
        case "com.apple.FinderInfo":
            guard value.count >= 32 else {
                logger.warning("FinderInfo too short: \(value.count) bytes")
                return
            }
            let finderInfo = FinderInfo(data: value)
            try await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                finderInfo: finderInfo
            )
            logger.info("Set FinderInfo via PROPPATCH for \(path): type=\(finderInfo.fileType), creator=\(finderInfo.creator)")

        case "com.apple.ResourceFork":
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                resourceFork: true,
                accessMode: .write
            )

            // Write in small chunks for Classic Mac compatibility
            var offset: UInt64 = 0
            let chunkSize = AFPConstants.writeChunkSize

            while offset < value.count {
                let end = min(Int(offset) + chunkSize, value.count)
                let chunk = value[Int(offset)..<end]
                _ = try await client.write(forkRefNum: forkRef, offset: Int32(truncatingIfNeeded: offset), data: Data(chunk))
                offset = UInt64(end)
            }

            try? await client.flushFork(forkRef)
            try? await client.closeFork(forkRef)
            logger.info("Set ResourceFork via PROPPATCH for \(path): \(value.count) bytes")

        default:
            logger.warning("Unknown Apple extended attribute: \(name)")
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

    /// Enumerate directory with caching to reduce AFP round-trips
    /// Finder sends many repeated PROPFIND requests for the same directory
    private func cachedEnumerate(volumeID: UInt16, directoryID: UInt32) async throws -> [AFPFileInfo] {
        let cacheKey = "\(volumeID):\(directoryID)"

        // Check cache first
        if let cached = listingCache[cacheKey] {
            if Date().timeIntervalSince(cached.timestamp) < listingCacheTTL {
                logger.debug("Cache hit for directory \(directoryID)")
                return cached.entries
            }
            // Cache expired, remove it
            listingCache.removeValue(forKey: cacheKey)
        }

        // Fetch from AFP server
        let entries = try await client.enumerate(volumeID: volumeID, directoryID: directoryID)

        // Cache the result
        listingCache[cacheKey] = (entries: entries, timestamp: Date())
        logger.debug("Cached \(entries.count) entries for directory \(directoryID)")

        return entries
    }

    /// Invalidate listing cache for a directory (call after modifications)
    private func invalidateListingCache(volumeID: UInt16, directoryID: UInt32) {
        let cacheKey = "\(volumeID):\(directoryID)"
        listingCache.removeValue(forKey: cacheKey)
    }

    /// Check if file has metadata (FinderInfo or resource fork)
    private nonisolated func hasMetadata(_ info: AFPFileInfo) -> Bool {
        let hasFinderInfo = info.finderInfo != nil && !info.finderInfo!.data.allSatisfy { $0 == 0 }
        let hasResourceFork = info.resourceForkLength > 0
        return hasFinderInfo || hasResourceFork
    }

    /// Check metadata cache for a file (call from actor context)
    private func checkMetadataCache(volumeName: String, path: String) -> (hasMetadata: Bool, info: AFPFileInfo?)? {
        let cacheKey = "\(volumeName)/\(path)"
        guard let cached = metadataCache[cacheKey] else { return nil }
        if Date().timeIntervalSince(cached.timestamp) > metadataCacheTTL {
            metadataCache.removeValue(forKey: cacheKey)
            return nil
        }
        return (cached.hasMetadata, cached.info)
    }

    /// Update metadata cache for a file (call from actor context)
    private func updateMetadataCache(volumeName: String, path: String, info: AFPFileInfo) {
        let cacheKey = "\(volumeName)/\(path)"
        metadataCache[cacheKey] = (hasMetadata: hasMetadata(info), info: info, timestamp: Date())
    }

    /// Update metadata cache for all files in a directory listing (call from actor context)
    private func updateMetadataCacheFromListing(volumeName: String, parentPath: String, entries: [AFPFileInfo]) {
        let now = Date()
        for entry in entries {
            let entryPath = parentPath.isEmpty ? entry.name : "\(parentPath)/\(entry.name)"
            let cacheKey = "\(volumeName)/\(entryPath)"
            metadataCache[cacheKey] = (hasMetadata: hasMetadata(entry), info: entry, timestamp: now)
        }
    }
}
