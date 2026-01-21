// AFPSMBBackend.swift
// SMBServer
//
// SMB backend that proxies operations to an AFP server
// Maps SMB operations to AFP protocol operations

import Foundation
import Logging
import AFPProtocol

/// SMB backend that proxies operations to an AFP server
public actor AFPSMBBackend: SMBBackend {
    private let logger = Logger(label: "com.classicshare.smb.afp")

    private let client: AFPClient
    private var isConnected = false

    /// Read-only mode: when true, write operations return access denied
    private let readOnly: Bool

    // Semaphore state to limit concurrent AFP operations
    // Classic Mac servers are slow and can't handle multiple simultaneous requests
    private let maxConcurrentAFP: Int = 1
    private var currentAFPCount: Int = 0
    private var afpWaiters: [CheckedContinuation<Void, Never>] = []

    // Track open volumes: tree ID -> (volume name, volume ID)
    private var openTrees: [UInt32: (name: String, volumeID: UInt16)] = [:]
    private var nextTreeID: UInt32 = 1

    // Track open file handles: handle ID -> SMBFileHandle
    private var openHandles: [UInt64: SMBFileHandle] = [:]
    private var nextHandleID: UInt64 = 1

    // Cache directory paths to their node IDs to avoid repeated lookups
    // Key format: "volumeID:path"
    private var dirIDCache: [String: UInt32] = [:]

    // Cache directory listings for query directory operations
    // Key: handle ID, Value: (entries, index)
    private var dirListingCache: [UInt64: (entries: [AFPFileInfo], index: Int)] = [:]

    // Credentials
    private var authenticatedUsername: String?
    private var authenticatedPassword: String?

    public init(client: AFPClient, readOnly: Bool = false) {
        self.client = client
        self.readOnly = readOnly
    }

    // MARK: - AFP Concurrency Limiting

    private func acquireAFP() async {
        if currentAFPCount < maxConcurrentAFP {
            currentAFPCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            afpWaiters.append(continuation)
        }
    }

    private func releaseAFP() {
        if let next = afpWaiters.first {
            afpWaiters.removeFirst()
            next.resume()
        } else {
            currentAFPCount -= 1
        }
    }

    // MARK: - Connection

    /// Connect to the AFP server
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

    // MARK: - SMBBackend Protocol

    public func authenticate(username: String, password: String) async throws -> Bool {
        if isConnected {
            // Validate credentials match
            return authenticatedUsername == username && authenticatedPassword == password
        }

        do {
            try await connect(username: username, password: password)
            return true
        } catch {
            logger.warning("Authentication failed for user '\(username)': \(error)")
            return false
        }
    }

    public func listShares() async throws -> [SMBShareInfo] {
        await acquireAFP()
        defer { releaseAFP() }

        let volumes = try await client.getVolumes()
        return volumes.map { vol in
            SMBShareInfo(name: vol.name, type: .disk, remark: nil)
        }
    }

    public func connectShare(name: String) async throws -> UInt32 {
        await acquireAFP()
        defer { releaseAFP() }

        let volumeID = try await client.openVolume(name: name)
        let treeID = nextTreeID
        nextTreeID += 1
        openTrees[treeID] = (name: name, volumeID: volumeID)
        logger.debug("Connected to share '\(name)' (treeID: \(treeID), volumeID: \(volumeID))")
        return treeID
    }

    public func disconnectShare(treeID: UInt32) async throws {
        guard let tree = openTrees.removeValue(forKey: treeID) else {
            throw SMBError.invalidHandle
        }

        await acquireAFP()
        defer { releaseAFP() }

        try await client.closeVolume(volumeID: tree.volumeID)
        logger.debug("Disconnected from share '\(tree.name)' (treeID: \(treeID))")
    }

    public func create(
        treeID: UInt32,
        path: String,
        accessMask: SMBAccessMask,
        attributes: SMBFileAttributes,
        shareAccess: SMBAccessMask,
        disposition: SMBCreateDisposition,
        options: SMBCreateOptions
    ) async throws -> SMBCreateResult {
        guard let tree = openTrees[treeID] else {
            throw SMBError.invalidHandle
        }

        // Check read-only mode for write operations
        if readOnly && (accessMask.hasWriteAccess || disposition != .open) {
            throw SMBError.readOnlyMode
        }

        await acquireAFP()
        defer { releaseAFP() }

        let volumeID = tree.volumeID
        let isDirectoryRequest = options.contains(.directoryFile)
        let (parentDirID, filename) = try await resolvePath(path, volumeID: volumeID)

        // Check if item exists
        var existingInfo: AFPFileInfo?
        do {
            existingInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: parentDirID, path: filename)
        } catch let error as AFPError {
            // Object not found is expected for some dispositions
            if case .afpError(let code, _) = error, code != -5018 && code != -5019 {
                throw SMBError.backendError(underlying: error)
            }
        }

        let itemExists = existingInfo != nil
        var action: SMBCreateAction

        // Handle disposition
        switch disposition {
        case .open:
            guard itemExists else {
                throw SMBError.fileNotFound(path)
            }
            action = .opened

        case .create:
            if itemExists {
                throw SMBError.fileExists(path)
            }
            if isDirectoryRequest {
                _ = try await client.createDirectory(volumeID: volumeID, directoryID: parentDirID, name: filename)
            } else {
                try await client.createFile(volumeID: volumeID, directoryID: parentDirID, name: filename)
            }
            action = .created

        case .openIf:
            if itemExists {
                action = .opened
            } else {
                if isDirectoryRequest {
                    _ = try await client.createDirectory(volumeID: volumeID, directoryID: parentDirID, name: filename)
                } else {
                    try await client.createFile(volumeID: volumeID, directoryID: parentDirID, name: filename)
                }
                action = .created
            }

        case .overwrite:
            guard itemExists else {
                throw SMBError.fileNotFound(path)
            }
            // For files, truncate to 0 (will happen when we open for write)
            action = .overwritten

        case .overwriteIf:
            if itemExists {
                action = .overwritten
            } else {
                if isDirectoryRequest {
                    _ = try await client.createDirectory(volumeID: volumeID, directoryID: parentDirID, name: filename)
                } else {
                    try await client.createFile(volumeID: volumeID, directoryID: parentDirID, name: filename)
                }
                action = .created
            }

        case .supersede:
            if itemExists {
                try await client.delete(volumeID: volumeID, directoryID: parentDirID, path: filename)
            }
            if isDirectoryRequest {
                _ = try await client.createDirectory(volumeID: volumeID, directoryID: parentDirID, name: filename)
            } else {
                try await client.createFile(volumeID: volumeID, directoryID: parentDirID, name: filename)
            }
            action = .superseded
        }

        // Get updated info
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: parentDirID, path: filename)

        // Create handle
        let handleID = nextHandleID
        nextHandleID += 1

        var handle: SMBFileHandle
        if info.isDirectory {
            handle = .directory(id: handleID, dirID: info.nodeID, volumeID: volumeID, path: path)
        } else {
            // Open fork if read or write access is requested
            if accessMask.hasReadAccess || accessMask.hasWriteAccess {
                let accessMode: AFPForkAccessMode = accessMask.hasWriteAccess ? .write : .read
                let forkRef = try await client.openFork(
                    volumeID: volumeID,
                    directoryID: parentDirID,
                    path: filename,
                    resourceFork: false,
                    accessMode: accessMode
                )
                handle = .file(id: handleID, forkRef: forkRef, volumeID: volumeID, path: path)
            } else {
                // No data access needed, just metadata
                handle = SMBFileHandle(id: handleID, isDirectory: false, volumeID: volumeID, path: path)
            }
        }

        openHandles[handleID] = handle

        let smbInfo = mapAFPToSMB(info, fileId: UInt64(info.nodeID))
        return SMBCreateResult(handle: handle, action: action, info: smbInfo)
    }

    public func close(handle: SMBFileHandle) async throws {
        guard openHandles.removeValue(forKey: handle.id) != nil else {
            throw SMBError.invalidHandle
        }

        // Clear any cached directory listing
        dirListingCache.removeValue(forKey: handle.id)

        // Close AFP fork if open
        if let forkRef = handle.afpForkRef {
            await acquireAFP()
            defer { releaseAFP() }

            try? await client.closeFork(forkRef)
        }

        logger.debug("Closed handle \(handle.id)")
    }

    public func read(handle: SMBFileHandle, offset: UInt64, length: UInt32) async throws -> Data {
        guard let forkRef = handle.afpForkRef else {
            throw SMBError.invalidHandle
        }

        await acquireAFP()
        defer { releaseAFP() }

        // Read in chunks
        var data = Data()
        var currentOffset = offset
        var remaining = length
        let chunkSize: UInt32 = 4096

        while remaining > 0 {
            let toRead = min(remaining, chunkSize)
            let chunk = try await client.read(
                forkRefNum: forkRef,
                offset: Int32(truncatingIfNeeded: currentOffset),
                length: Int32(toRead)
            )
            if chunk.isEmpty { break }
            data.append(chunk)
            currentOffset += UInt64(chunk.count)
            remaining -= UInt32(chunk.count)
        }

        return data
    }

    public func write(handle: SMBFileHandle, offset: UInt64, data: Data) async throws -> UInt32 {
        guard !readOnly else {
            throw SMBError.readOnlyMode
        }

        guard let forkRef = handle.afpForkRef else {
            throw SMBError.invalidHandle
        }

        await acquireAFP()
        defer { releaseAFP() }

        // Write in chunks
        var currentOffset = offset
        var bytesWritten: UInt32 = 0
        let chunkSize = 512  // Small chunks for Classic Mac compatibility

        while bytesWritten < data.count {
            let end = min(Int(bytesWritten) + chunkSize, data.count)
            let chunk = data[Int(bytesWritten)..<end]
            _ = try await client.write(
                forkRefNum: forkRef,
                offset: Int32(truncatingIfNeeded: currentOffset),
                data: Data(chunk)
            )
            currentOffset += UInt64(chunk.count)
            bytesWritten += UInt32(chunk.count)
        }

        return bytesWritten
    }

    public func flush(handle: SMBFileHandle) async throws {
        guard let forkRef = handle.afpForkRef else {
            return  // No-op for directories or metadata-only handles
        }

        await acquireAFP()
        defer { releaseAFP() }

        try await client.flushFork(forkRef)
    }

    public func delete(treeID: UInt32, path: String) async throws {
        guard !readOnly else {
            throw SMBError.readOnlyMode
        }

        guard let tree = openTrees[treeID] else {
            throw SMBError.invalidHandle
        }

        await acquireAFP()
        defer { releaseAFP() }

        let (parentDirID, filename) = try await resolvePath(path, volumeID: tree.volumeID)
        try await client.delete(volumeID: tree.volumeID, directoryID: parentDirID, path: filename)
    }

    public func rename(treeID: UInt32, oldPath: String, newPath: String, replaceIfExists: Bool) async throws {
        guard !readOnly else {
            throw SMBError.readOnlyMode
        }

        guard let tree = openTrees[treeID] else {
            throw SMBError.invalidHandle
        }

        await acquireAFP()
        defer { releaseAFP() }

        let volumeID = tree.volumeID
        let (oldDirID, oldFilename) = try await resolvePath(oldPath, volumeID: volumeID)
        let (newDirID, newFilename) = try await resolvePath(newPath, volumeID: volumeID)

        // Check if destination exists
        if replaceIfExists {
            do {
                _ = try await client.getFileDirParams(volumeID: volumeID, directoryID: newDirID, path: newFilename)
                // Exists, delete it
                try await client.delete(volumeID: volumeID, directoryID: newDirID, path: newFilename)
            } catch {
                // Doesn't exist, that's fine
            }
        }

        if oldDirID == newDirID {
            // Same directory - use rename
            try await client.rename(volumeID: volumeID, directoryID: oldDirID, oldPath: oldFilename, newName: newFilename)
        } else {
            // Cross-directory - use moveAndRename
            try await client.moveAndRename(
                volumeID: volumeID,
                srcDirectoryID: oldDirID,
                srcPath: oldFilename,
                dstDirectoryID: newDirID,
                dstPath: newFilename
            )
        }
    }

    public func queryDirectory(
        handle: SMBFileHandle,
        pattern: String,
        infoClass: SMBDirectoryInfoClass,
        flags: UInt8
    ) async throws -> [SMBFileInfo] {
        guard handle.isDirectory, let dirID = handle.afpDirectoryID else {
            throw SMBError.notADirectory(handle.path)
        }

        let restartScan = (flags & 0x01) != 0
        let returnSingleEntry = (flags & 0x02) != 0

        // Check if we have a cached listing
        if !restartScan, let cached = dirListingCache[handle.id] {
            if returnSingleEntry {
                if cached.index < cached.entries.count {
                    let entry = cached.entries[cached.index]
                    dirListingCache[handle.id] = (entries: cached.entries, index: cached.index + 1)
                    return [mapAFPToSMB(entry, fileId: UInt64(entry.nodeID))]
                } else {
                    return []  // No more entries
                }
            } else {
                // Return remaining entries
                let remaining = Array(cached.entries[cached.index...])
                dirListingCache[handle.id] = (entries: cached.entries, index: cached.entries.count)
                return remaining.map { mapAFPToSMB($0, fileId: UInt64($0.nodeID)) }
            }
        }

        // Fetch from AFP
        await acquireAFP()
        defer { releaseAFP() }

        let entries = try await client.enumerate(volumeID: handle.volumeID, directoryID: dirID)

        // Filter by pattern (basic wildcard support)
        let filtered = filterByPattern(entries, pattern: pattern)

        // Cache the listing
        if returnSingleEntry {
            if filtered.isEmpty {
                return []
            }
            dirListingCache[handle.id] = (entries: filtered, index: 1)
            return [mapAFPToSMB(filtered[0], fileId: UInt64(filtered[0].nodeID))]
        } else {
            dirListingCache[handle.id] = (entries: filtered, index: filtered.count)
            return filtered.map { mapAFPToSMB($0, fileId: UInt64($0.nodeID)) }
        }
    }

    public func queryInfo(handle: SMBFileHandle, infoClass: SMBFileInfoClass) async throws -> SMBFileInfo {
        await acquireAFP()
        defer { releaseAFP() }

        // Parse path to get parent dir and filename
        let (parentDirID, filename) = try await resolvePath(handle.path, volumeID: handle.volumeID)
        let info = try await client.getFileDirParams(volumeID: handle.volumeID, directoryID: parentDirID, path: filename)

        return mapAFPToSMB(info, fileId: UInt64(info.nodeID))
    }

    public func setInfo(handle: SMBFileHandle, infoClass: SMBFileInfoClass, info: SMBFileInfo) async throws {
        guard !readOnly else {
            throw SMBError.readOnlyMode
        }

        // AFP has limited support for setting file info
        // We can set FinderInfo via setFileDirParams but not timestamps directly
        logger.debug("setInfo called for \(handle.path) with class \(infoClass) - limited support")
    }

    public func queryFilesystemInfo(treeID: UInt32, infoClass: SMBFilesystemInfoClass) async throws -> Any {
        guard let tree = openTrees[treeID] else {
            throw SMBError.invalidHandle
        }

        switch infoClass {
        case .volumeInformation:
            return SMBVolumeInfo(
                creationTime: Date(),
                volumeSerialNumber: UInt32(tree.volumeID),
                volumeLabel: tree.name,
                supportsObjects: false
            )

        case .sizeInformation, .fullSizeInformation:
            // AFP doesn't provide detailed volume size info easily
            // Return a reasonable default
            return SMBFilesystemSizeInfo(
                totalAllocationUnits: 1000000,
                availableAllocationUnits: 500000,
                sectorsPerAllocationUnit: 8,
                bytesPerSector: 512
            )

        case .attributeInformation:
            return SMBFilesystemAttributeInfo.standard

        case .deviceInformation:
            return (deviceType: UInt32(0x07), characteristics: UInt32(0x10))  // FILE_DEVICE_DISK, FILE_REMOTE_DEVICE

        case .objectIdInformation:
            throw SMBError.unsupportedInfoClass(infoClass.rawValue)

        case .sectorSizeInformation:
            return (
                logicalBytesPerSector: UInt32(512),
                physicalBytesPerSector: UInt32(512)
            )
        }
    }

    // MARK: - Named Streams (Resource Fork Support)

    public func readStream(handle: SMBFileHandle, streamName: String, offset: UInt64, length: UInt32) async throws -> Data? {
        // Support resource fork as :AFP_Resource or ::$DATA
        let isResourceFork = streamName == ":AFP_Resource" ||
                            streamName.contains("$DATA") ||
                            streamName == "com.apple.ResourceFork"

        guard isResourceFork else {
            return nil
        }

        await acquireAFP()
        defer { releaseAFP() }

        let (parentDirID, filename) = try await resolvePath(handle.path, volumeID: handle.volumeID)
        let info = try await client.getFileDirParams(volumeID: handle.volumeID, directoryID: parentDirID, path: filename)

        guard info.resourceForkLength > 0 else {
            return nil
        }

        let forkRef = try await client.openFork(
            volumeID: handle.volumeID,
            directoryID: parentDirID,
            path: filename,
            resourceFork: true,
            accessMode: .read
        )

        defer {
            Task { try? await client.closeFork(forkRef) }
        }

        // Read the requested range
        var data = Data()
        var currentOffset = offset
        var remaining = min(length, UInt32(info.resourceForkLength) - UInt32(offset))
        let chunkSize: UInt32 = 4096

        while remaining > 0 {
            let toRead = min(remaining, chunkSize)
            let chunk = try await client.read(
                forkRefNum: forkRef,
                offset: Int32(truncatingIfNeeded: currentOffset),
                length: Int32(toRead)
            )
            if chunk.isEmpty { break }
            data.append(chunk)
            currentOffset += UInt64(chunk.count)
            remaining -= UInt32(chunk.count)
        }

        return data
    }

    public func writeStream(handle: SMBFileHandle, streamName: String, offset: UInt64, data: Data) async throws -> UInt32 {
        guard !readOnly else {
            throw SMBError.readOnlyMode
        }

        let isResourceFork = streamName == ":AFP_Resource" ||
                            streamName.contains("$DATA") ||
                            streamName == "com.apple.ResourceFork"

        guard isResourceFork else {
            throw SMBError.unsupportedOperation("Stream not supported: \(streamName)")
        }

        await acquireAFP()
        defer { releaseAFP() }

        let (parentDirID, filename) = try await resolvePath(handle.path, volumeID: handle.volumeID)

        let forkRef = try await client.openFork(
            volumeID: handle.volumeID,
            directoryID: parentDirID,
            path: filename,
            resourceFork: true,
            accessMode: .write
        )

        defer {
            Task {
                try? await client.flushFork(forkRef)
                try? await client.closeFork(forkRef)
            }
        }

        // Write in chunks
        var currentOffset = offset
        var bytesWritten: UInt32 = 0
        let chunkSize = 512

        while bytesWritten < data.count {
            let end = min(Int(bytesWritten) + chunkSize, data.count)
            let chunk = data[Int(bytesWritten)..<end]
            _ = try await client.write(
                forkRefNum: forkRef,
                offset: Int32(truncatingIfNeeded: currentOffset),
                data: Data(chunk)
            )
            currentOffset += UInt64(chunk.count)
            bytesWritten += UInt32(chunk.count)
        }

        return bytesWritten
    }

    public func listStreams(handle: SMBFileHandle) async throws -> [SMBStreamInfo] {
        await acquireAFP()
        defer { releaseAFP() }

        let (parentDirID, filename) = try await resolvePath(handle.path, volumeID: handle.volumeID)
        let info = try await client.getFileDirParams(volumeID: handle.volumeID, directoryID: parentDirID, path: filename)

        var streams: [SMBStreamInfo] = []

        // Data stream (main file content)
        streams.append(SMBStreamInfo(name: "::$DATA", size: UInt64(info.dataForkLength)))

        // Resource fork stream (if present)
        if info.resourceForkLength > 0 {
            streams.append(SMBStreamInfo(name: ":AFP_Resource:$DATA", size: UInt64(info.resourceForkLength)))
        }

        return streams
    }

    // MARK: - Helper Methods

    /// Resolve a path to (parentDirectoryID, filename)
    private func resolvePath(_ path: String, volumeID: UInt16) async throws -> (directoryID: UInt32, filename: String) {
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        if cleanPath.isEmpty {
            return (2, "")  // Root directory
        }

        let components = cleanPath.split(separator: "/").map(String.init)
            .flatMap { $0.split(separator: "\\").map(String.init) }

        if components.isEmpty {
            return (2, "")
        }

        if components.count == 1 {
            return (2, components[0])
        }

        // Build parent path
        let parentComponents = Array(components.dropLast())
        let parentPath = parentComponents.joined(separator: "/")
        let cacheKey = "\(volumeID):\(parentPath)"

        // Check cache
        if let cachedDirID = dirIDCache[cacheKey] {
            return (cachedDirID, components.last!)
        }

        // Traverse directories
        var currentDirID: UInt32 = 2
        var pathSoFar = ""

        for component in parentComponents {
            pathSoFar = pathSoFar.isEmpty ? component : "\(pathSoFar)/\(component)"
            let intermediateCacheKey = "\(volumeID):\(pathSoFar)"

            if let cachedID = dirIDCache[intermediateCacheKey] {
                currentDirID = cachedID
                continue
            }

            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: currentDirID, path: component)
            guard info.isDirectory else {
                throw SMBError.notADirectory(pathSoFar)
            }
            currentDirID = info.nodeID
            dirIDCache[intermediateCacheKey] = currentDirID
        }

        return (currentDirID, components.last!)
    }

    /// Map AFP file info to SMB file info
    private nonisolated func mapAFPToSMB(_ info: AFPFileInfo, fileId: UInt64) -> SMBFileInfo {
        let modDate = info.modificationDate ?? Date()
        let createDate = info.creationDate ?? Date()

        var attributes: SMBFileAttributes = []
        if info.isDirectory {
            attributes.insert(.directory)
        }
        // Could map FinderInfo invisible flag to hidden, etc.

        return SMBFileInfo(
            name: sanitizeFilename(info.name),
            isDirectory: info.isDirectory,
            size: UInt64(info.dataForkLength),
            allocationSize: nil,
            creationTime: createDate,
            lastAccessTime: modDate,
            lastWriteTime: modDate,
            changeTime: modDate,
            attributes: attributes,
            fileId: fileId
        )
    }

    /// Strip control characters from filename
    private nonisolated func sanitizeFilename(_ name: String) -> String {
        name.filter { char in
            guard let scalar = char.unicodeScalars.first else { return true }
            let value = scalar.value
            return value >= 0x20 && value != 0x7F
        }
    }

    /// Filter entries by wildcard pattern
    private nonisolated func filterByPattern(_ entries: [AFPFileInfo], pattern: String) -> [AFPFileInfo] {
        if pattern == "*" || pattern == "*.*" {
            return entries
        }

        // Basic wildcard matching
        let regexPattern = "^" + pattern
            .replacingOccurrences(of: ".", with: "\\.")
            .replacingOccurrences(of: "*", with: ".*")
            .replacingOccurrences(of: "?", with: ".") + "$"

        guard let regex = try? NSRegularExpression(pattern: regexPattern, options: .caseInsensitive) else {
            return entries
        }

        return entries.filter { entry in
            let range = NSRange(entry.name.startIndex..<entry.name.endIndex, in: entry.name)
            return regex.firstMatch(in: entry.name, range: range) != nil
        }
    }
}
