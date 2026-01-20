// AFPWebDAVBackend.swift
// WebDAVServer
//
// WebDAV backend that proxies to an AFP server

import Foundation
import Logging
import AFPProtocol
import Utilities

/// Simple async lock for serializing operations
private actor AsyncLock {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func lock() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func unlock() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }
}

/// WebDAV backend that proxies operations to an AFP server
public actor AFPWebDAVBackend: WebDAVBackend {
    private let logger = Logger(label: "com.classicshare.webdav.afp")

    private let client: AFPClient
    private let volumeName: String
    private let basePath: String  // Export path prefix (e.g., "/Mac7")
    private var volumeID: UInt16 = 0
    private var isConnected = false

    /// Read-only mode: when true, write operations return forbidden
    private let readOnly: Bool

    // Serialize all AFP operations to prevent concurrent requests
    private let afpLock = AsyncLock()

    // Cache directory paths to their node IDs to avoid repeated lookups
    private var dirIDCache: [String: UInt32] = [:]

    public init(client: AFPClient, volumeName: String, basePath: String, readOnly: Bool = false) {
        self.client = client
        self.volumeName = volumeName
        self.basePath = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
        self.readOnly = readOnly
    }

    /// Connect to the AFP server and open the volume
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

        volumeID = try await client.openVolume(name: volumeName)
        isConnected = true
        logger.info("Connected to AFP volume '\(volumeName)' (ID: \(volumeID))\(readOnly ? " [read-only]" : "")")
    }

    // MARK: - WebDAVBackend Protocol

    public func getInfo(path: String) async throws -> WebDAVFileInfo {
        // Fast-fail for files that don't need to be served via WebDAV
        let filename = (path as NSString).lastPathComponent
        if shouldSkipFile(filename) {
            throw WebDAVError.notFound
        }

        let afpPath = translatePath(path)
        logger.debug("getInfo: '\(afpPath)'")
        await afpLock.lock()
        do {
            let (dirID, filename) = try await resolvePath(afpPath)
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            await afpLock.unlock()
            logger.debug("getInfo done: '\(afpPath)'")
            return mapAFPToWebDAV(info, href: path)
        } catch {
            await afpLock.unlock()
            throw error
        }
    }

    public func readFile(path: String) async throws -> Data {
        let filename = (path as NSString).lastPathComponent

        // Check if this is an AppleDouble request (._filename)
        if filename.hasPrefix("._") {
            let realName = String(filename.dropFirst(2))
            // Don't serve AppleDouble for skipped files
            if shouldSkipFile(realName) {
                throw WebDAVError.notFound
            }
            let parentPath = (path as NSString).deletingLastPathComponent
            let realPath = (parentPath as NSString).appendingPathComponent(realName)
            return try await readAppleDouble(path: realPath)
        }

        // Fast-fail for files that don't need to be served via WebDAV
        if shouldSkipFile(filename) {
            throw WebDAVError.notFound
        }

        let afpPath = translatePath(path)
        logger.debug("readFile: webdav='\(path)' afp='\(afpPath)'")

        await afpLock.lock()
        do {
            let (dirID, filename) = try await resolvePath(afpPath)
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

            guard !info.isDirectory else {
                await afpLock.unlock()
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

            // Read in chunks - use smaller chunk size due to ATP packet limits (~578 bytes)
            // Keep reading until we get an empty chunk (true EOF indicated by error -5009)
            var data = Data()
            var offset: UInt64 = 0
            let chunkSize: UInt32 = 4096  // Request larger chunks, server will return what it can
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
            await afpLock.unlock()
            return data
        } catch {
            await afpLock.unlock()
            throw error
        }
    }

    public func writeFile(path: String, data: Data) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }

        let lastComponent = (path as NSString).lastPathComponent

        // Check if this is an AppleDouble write (._filename)
        if lastComponent.hasPrefix("._") {
            let realName = String(lastComponent.dropFirst(2))
            // Don't write AppleDouble for skipped files
            if shouldSkipFile(realName) {
                return true  // Pretend we wrote it
            }
            let parentPath = (path as NSString).deletingLastPathComponent
            let realPath = (parentPath as NSString).appendingPathComponent(realName)
            try await writeAppleDouble(path: realPath, data: data)
            return true
        }

        // Fast-fail for files that shouldn't be written to Classic Mac
        if shouldSkipFile(lastComponent) {
            return true  // Pretend we wrote it to avoid Finder errors
        }

        let afpPath = translatePath(path)

        // Resolve path to (dirID, filename)
        let (dirID, filename) = try await resolvePath(afpPath)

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

        defer {
            Task { try? await client.closeFork(forkRef) }
        }

        // Write in chunks
        var offset: UInt64 = 0
        let chunkSize = 65536

        while offset < data.count {
            let end = min(Int(offset) + chunkSize, data.count)
            let chunk = data[Int(offset)..<end]
            _ = try await client.write(forkRefNum: forkRef, offset: Int32(truncatingIfNeeded: offset), data: Data(chunk))
            offset = UInt64(end)
        }

        return created
    }

    public func delete(path: String) async throws {
        guard !readOnly else { throw WebDAVError.forbidden }

        let afpPath = translatePath(path)
        let (dirID, filename) = try await resolvePath(afpPath)
        try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
    }

    public func createDirectory(path: String) async throws {
        guard !readOnly else { throw WebDAVError.forbidden }

        let afpPath = translatePath(path)
        let (dirID, filename) = try await resolvePath(afpPath)
        _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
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

        let fromAFP = translatePath(from)
        let toAFP = translatePath(to)

        // Check if destination exists
        var created = true
        if overwrite {
            do {
                let (toDirID, toFilename) = try await resolvePath(toAFP)
                _ = try await client.getFileDirParams(volumeID: volumeID, directoryID: toDirID, path: toFilename)
                // Exists, delete it
                try await client.delete(volumeID: volumeID, directoryID: toDirID, path: toFilename)
                created = false
            } catch {
                // Doesn't exist, that's fine
            }
        }

        // AFP rename can move within same directory
        // For cross-directory moves, we need to do copy + delete
        let fromDir = (from as NSString).deletingLastPathComponent
        let toDir = (to as NSString).deletingLastPathComponent
        let newName = (to as NSString).lastPathComponent

        if fromDir == toDir {
            // Same directory - use rename
            let (fromDirID, fromFilename) = try await resolvePath(fromAFP)
            try await client.rename(volumeID: volumeID, directoryID: fromDirID, oldPath: fromFilename, newName: newName)
        } else {
            // Cross-directory move - copy then delete
            _ = try await copy(from: from, to: to, overwrite: overwrite)
            try await delete(path: from)
        }

        return created
    }

    public func listProperties(path: String, depth: Int) async throws -> [WebDAVFileInfo] {
        // Fast-fail for files that don't need to be served via WebDAV
        let filename = (path as NSString).lastPathComponent
        if shouldSkipFile(filename) {
            throw WebDAVError.notFound
        }

        let afpPath = translatePath(path)
        logger.debug("listProperties: '\(afpPath)' depth=\(depth)")

        await afpLock.lock()
        do {
            // Resolve path to (dirID, filename)
            let (dirID, filename) = try await resolvePath(afpPath)
            // Get info for the path itself
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            logger.debug("listProperties: got info for '\(afpPath)'")
            var results = [mapAFPToWebDAV(info, href: path)]

            // If depth > 0 and it's a directory, list children
            if depth > 0 && info.isDirectory {
                logger.debug("listProperties: enumerating children of '\(afpPath)'")
                let children = try await client.enumerate(volumeID: volumeID, directoryID: info.nodeID)
                logger.debug("listProperties: got \(children.count) children for '\(afpPath)'")
                for child in children {
                    // Sanitize name for href (AFP may include invisible sort-order chars)
                    let cleanName = sanitizeFilename(child.name)
                    // Skip files that shouldn't be shown in listings
                    if shouldSkipFile(cleanName) {
                        continue
                    }
                    let childHref = path.hasSuffix("/") ? "\(path)\(cleanName)" : "\(path)/\(cleanName)"
                    results.append(mapAFPToWebDAV(child, href: childHref))
                }
            }

            await afpLock.unlock()
            logger.debug("listProperties: done '\(afpPath)' returning \(results.count) items")
            return results
        } catch {
            await afpLock.unlock()
            throw error
        }
    }

    // MARK: - AppleDouble Support

    private func readAppleDouble(path: String) async throws -> Data {
        let afpPath = translatePath(path)
        let (dirID, filename) = try await resolvePath(afpPath)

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

    private func writeAppleDouble(path: String, data: Data) async throws {
        let afpPath = translatePath(path)
        let (dirID, filename) = try await resolvePath(afpPath)

        // Parse AppleDouble
        guard let parsed = AppleDouble.parse(data) else {
            logger.warning("Invalid AppleDouble data for \(path)")
            return
        }

        // Write FinderInfo if present (via SetFileDirParams)
        if let finderInfo = parsed.finderInfo, finderInfo.count >= 16 {
            // TODO: Implement SetFileDirParams to set FinderInfo
            logger.debug("Would set FinderInfo for \(path)")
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

    // MARK: - Helpers

    private func translatePath(_ webdavPath: String) -> String {
        // Remove the base path prefix
        var path = webdavPath

        // Remove leading base path
        if path.hasPrefix(basePath) {
            path = String(path.dropFirst(basePath.count))
        }

        // Remove leading slash
        if path.hasPrefix("/") {
            path = String(path.dropFirst())
        }

        // Remove trailing slash (WebDAV clients often add these for directories)
        if path.hasSuffix("/") {
            path = String(path.dropLast())
        }

        return path
    }

    /// Resolve a multi-component path to (directoryID, filename)
    /// AFP doesn't support multi-component paths directly, so we traverse directory by directory
    /// Uses a cache to avoid repeated directory lookups
    private func resolvePath(_ path: String) async throws -> (directoryID: UInt32, filename: String) {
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

        // Check cache first
        if let cachedDirID = dirIDCache[parentPath] {
            return (cachedDirID, components[components.count - 1])
        }

        // Multiple components - traverse to parent directory
        var currentDirID: UInt32 = 2  // Start at root
        var pathSoFar = ""

        for i in 0..<parentComponents.count {
            let component = parentComponents[i]
            pathSoFar = pathSoFar.isEmpty ? component : "\(pathSoFar)/\(component)"

            // Check cache for this intermediate path
            if let cachedID = dirIDCache[pathSoFar] {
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
            dirIDCache[pathSoFar] = currentDirID
        }

        return (currentDirID, components[components.count - 1])
    }

    private func mapAFPToWebDAV(_ info: AFPFileInfo, href: String) -> WebDAVFileInfo {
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
    private func sanitizeFilename(_ name: String) -> String {
        name.filter { char in
            guard let scalar = char.unicodeScalars.first else { return true }
            let value = scalar.value
            return value >= 0x20 && value != 0x7F
        }
    }

    /// Check if a file should be skipped (not served via WebDAV)
    /// These are HFS metadata files, macOS invisible files, or large database files
    /// that cause timeouts when Finder requests them but doesn't actually need them
    private func shouldSkipFile(_ name: String) -> Bool {
        // AppleDouble sidecar files (synthesized on demand, not real files)
        if name.hasPrefix("._") {
            return true
        }

        // HFS Desktop Database files (large, cause timeouts)
        if name == "Desktop DF" || name == "Desktop DB" {
            return true
        }

        // macOS metadata files
        if name == ".DS_Store" || name == ".Spotlight-V100" || name == ".Trashes" {
            return true
        }

        // Find By Content indexes
        if name == ".FBCIndex" || name == ".FBCLockFolder" {
            return true
        }

        // Icon files (Icon\r has a carriage return)
        if name.hasPrefix("Icon") && name.count <= 5 {
            return true
        }

        // Temporary files
        if name.hasPrefix(".~") || name.hasSuffix(".tmp") {
            return true
        }

        // macOS bundle detection - Finder checks for Contents subdirectory
        if name == "Contents" {
            return true
        }

        return false
    }
}
