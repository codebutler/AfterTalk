// AFPBackend.swift
// SMBServer
//
// SMB backend that proxies to an AFP server
// Exposes AFP volumes via SMB for modern client access

import Foundation
import Logging
import AFPProtocol
import Shared
import Utilities

// MARK: - Directory Enumeration Cache

/// Cache for directory enumeration results to reduce AFP calls.
/// When macOS Finder lists a directory, it first does QUERY_DIRECTORY with pattern=*
/// (getting all entries), then immediately does individual QUERY_DIRECTORY calls for
/// each file (with specific filename patterns). This cache serves those individual
/// queries from the initial enumeration results.
struct DirectoryEnumerationCache {
    /// Cache entry storing directory entry metadata and timing info
    struct CacheEntry {
        let entry: SMBDirectoryEntry
        let mtime: Date          // File's modification time for staleness detection
        let cachedAt: Date       // When this entry was cached
    }

    /// Cache storage: Key = "dirPath/fileName"
    private var entries: [String: CacheEntry] = [:]

    /// TTL for cache entries (5 seconds as per design doc)
    private let ttl: TimeInterval = 5.0

    /// Make a cache key from directory path and filename
    private func makeKey(dirPath: String, fileName: String) -> String {
        if dirPath.isEmpty {
            return fileName
        }
        return "\(dirPath)/\(fileName)"
    }

    /// Populate cache from directory enumeration results
    /// - Parameters:
    ///   - dirPath: The directory path that was enumerated
    ///   - entries: The directory entries returned from enumeration
    mutating func populate(dirPath: String, entries: [SMBDirectoryEntry]) {
        let now = Date()
        for entry in entries {
            // Skip . and .. entries - they don't get queried individually
            guard entry.fileName != "." && entry.fileName != ".." else { continue }

            let key = makeKey(dirPath: dirPath, fileName: entry.fileName)
            // Convert FILETIME back to Date for mtime
            let mtime = fileTimeToDate(entry.lastWriteTime)
            self.entries[key] = CacheEntry(entry: entry, mtime: mtime, cachedAt: now)
        }
    }

    /// Look up a cached entry
    /// - Parameters:
    ///   - dirPath: The directory path
    ///   - fileName: The filename to look up
    /// - Returns: The cached entry if found and within TTL, nil otherwise
    func get(dirPath: String, fileName: String) -> SMBDirectoryEntry? {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        guard let cached = entries[key] else {
            return nil
        }

        // Check TTL
        let age = Date().timeIntervalSince(cached.cachedAt)
        if age < ttl {
            return cached.entry
        }

        // TTL expired - return nil (caller will fetch fresh and can validate mtime)
        return nil
    }

    /// Get cached entry with mtime for validation after TTL expires
    /// - Parameters:
    ///   - dirPath: The directory path
    ///   - fileName: The filename to look up
    /// - Returns: Tuple of (entry, mtime, isExpired) if found, nil if not in cache
    func getWithMtime(dirPath: String, fileName: String) -> (entry: SMBDirectoryEntry, mtime: Date, isExpired: Bool)? {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        guard let cached = entries[key] else {
            return nil
        }

        let age = Date().timeIntervalSince(cached.cachedAt)
        let isExpired = age >= ttl
        return (cached.entry, cached.mtime, isExpired)
    }

    /// Refresh TTL for an entry (used when mtime validation passes)
    /// - Parameters:
    ///   - dirPath: The directory path
    ///   - fileName: The filename
    mutating func refreshTTL(dirPath: String, fileName: String) {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        guard let cached = entries[key] else { return }
        entries[key] = CacheEntry(entry: cached.entry, mtime: cached.mtime, cachedAt: Date())
    }

    /// Update a cached entry (used when mtime validation fails and fresh data is fetched)
    /// - Parameters:
    ///   - dirPath: The directory path
    ///   - fileName: The filename
    ///   - entry: The new entry data
    mutating func update(dirPath: String, fileName: String, entry: SMBDirectoryEntry) {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        let mtime = fileTimeToDate(entry.lastWriteTime)
        entries[key] = CacheEntry(entry: entry, mtime: mtime, cachedAt: Date())
    }

    /// Invalidate a specific cache entry (called on write operations)
    /// - Parameters:
    ///   - path: Full file path (e.g., "dir/subdir/filename")
    mutating func invalidate(path: String) {
        entries.removeValue(forKey: path)
    }

    /// Invalidate all entries in a directory (called when directory contents change)
    /// - Parameter dirPath: The directory path
    mutating func invalidateDirectory(dirPath: String) {
        let prefix = dirPath.isEmpty ? "" : "\(dirPath)/"
        entries = entries.filter { key, _ in
            if dirPath.isEmpty {
                // Root directory: remove entries that don't contain /
                return key.contains("/")
            }
            return !key.hasPrefix(prefix)
        }
    }

    /// Clear all cached entries
    mutating func clear() {
        entries.removeAll()
    }

    /// Convert FILETIME (100-ns intervals since 1601) to Date
    private func fileTimeToDate(_ fileTime: UInt64) -> Date {
        let unixTime = Double(fileTime) / 10_000_000.0 - 11644473600.0
        return Date(timeIntervalSince1970: unixTime)
    }
}

/// SMB backend that proxies operations to an AFP server
/// Maps SMB file operations to AFP protocol commands
public actor AFPBackend: SMBBackend {
    private let logger = Logger(label: "com.classicshare.smb.afp")

    private let client: AFPClient
    private var isConnected = false

    /// Read-only mode: when true, write operations return access denied
    private let readOnly: Bool

    /// Helper for AppleDouble operations with caching
    private let appleDoubleHelper: AppleDoubleHelper

    /// Cache for directory enumeration results - reduces AFP calls for QUERY_DIRECTORY
    private var directoryCache = DirectoryEnumerationCache()

    /// Stable timestamp for root directory (avoids Finder thinking root changed)
    private let rootTimestamp = Date()

    /// Epoch fallback for files with missing dates (should not happen if AFP returns dates)
    private static let epochDate = Date(timeIntervalSince1970: 0)

    // Track open volumes: volume name -> volume ID
    private var openVolumes: [String: UInt16] = [:]

    // Cache directory paths to their node IDs to avoid repeated lookups
    // Key format: "VolumeName/path/to/dir"
    private var dirIDCache: [String: (dirID: UInt32, timestamp: Date)] = [:]
    private let dirIDCacheTTL: TimeInterval = 60  // 60 seconds

    // Default volume name (first volume opened)
    private var defaultVolumeName: String?
    private var defaultVolumeID: UInt16?

    // AppleDouble caching now handled by appleDoubleHelper

    // Buffer for AppleDouble writes - accumulates data until we have enough to parse
    // Key: normalized path, Value: accumulated data
    private var appleDoubleWriteBuffer: [String: Data] = [:]

    // Cache open AFP fork references to avoid repeated open/close cycles
    // Key: file path, Value: (forkRef, volumeID, dirID, filename, timestamp)
    private var openForkCache: [String: (forkRef: UInt16, volumeID: UInt16, dirID: UInt32, filename: String, timestamp: Date)] = [:]
    private let openForkCacheMaxCount: Int = 10  // Max open forks to cache
    private let openForkCacheMaxAge: TimeInterval = 60  // Close forks after 1 minute idle

    public init(client: AFPClient, readOnly: Bool = false) {
        self.client = client
        self.readOnly = readOnly
        self.appleDoubleHelper = AppleDoubleHelper(
            client: client,
            cacheTTL: 60,
            logger: Logger(label: "com.classicshare.smb.appledouble")
        )
    }

    /// Connect to the AFP server and authenticate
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

        // Get volumes and open the first one as default
        let volumes = try await client.getVolumes()
        if let firstVolume = volumes.first {
            let volumeID = try await client.openVolume(name: firstVolume.name)
            openVolumes[firstVolume.name] = volumeID
            defaultVolumeName = firstVolume.name
            defaultVolumeID = volumeID
            logger.info("Opened default volume '\(firstVolume.name)' (ID: \(volumeID))")
        }

        isConnected = true
        logger.info("Connected to AFP server\(readOnly ? " [read-only]" : "")")
    }

    /// Check if connected
    public var connected: Bool {
        isConnected
    }

    /// Get the default volume ID
    private func getDefaultVolumeID() throws -> UInt16 {
        guard let volumeID = defaultVolumeID else {
            throw NTStatus.accessDenied
        }
        return volumeID
    }

    /// Resolve a multi-component path to (directoryID, filename)
    /// AFP doesn't support multi-component paths directly, so we traverse directory by directory
    private func resolvePath(_ path: SMBPath) async throws -> (volumeID: UInt16, directoryID: UInt32, filename: String) {
        let volumeID = try getDefaultVolumeID()
        let volumeName = defaultVolumeName ?? ""

        let components = path.components
        if components.isEmpty {
            return (volumeID, 2, "")  // Root directory
        }

        if components.count == 1 {
            // Single component - look up from root
            return (volumeID, 2, components[0])
        }

        // Build the parent path (everything except the last component)
        let parentComponents = Array(components.dropLast())
        let parentPath = parentComponents.joined(separator: "/")
        let cacheKey = "\(volumeName)/\(parentPath)"

        // Check cache first
        if let cached = dirIDCache[cacheKey] {
            if Date().timeIntervalSince(cached.timestamp) > dirIDCacheTTL {
                dirIDCache.removeValue(forKey: cacheKey)
            } else {
                return (volumeID, cached.dirID, components.last!)
            }
        }

        // Traverse to parent directory
        var currentDirID: UInt32 = 2  // Start at root
        var pathSoFar = ""

        for component in parentComponents {
            pathSoFar = pathSoFar.isEmpty ? component : "\(pathSoFar)/\(component)"
            let intermediateCacheKey = "\(volumeName)/\(pathSoFar)"

            // Check cache for this intermediate path
            if let cached = dirIDCache[intermediateCacheKey] {
                if Date().timeIntervalSince(cached.timestamp) > dirIDCacheTTL {
                    dirIDCache.removeValue(forKey: intermediateCacheKey)
                } else {
                    currentDirID = cached.dirID
                    continue
                }
            }

            // Look up this directory
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: currentDirID, path: component)
            guard info.isDirectory else {
                throw NTStatus.objectNameNotFound
            }
            currentDirID = info.nodeID

            // Cache this directory
            dirIDCache[intermediateCacheKey] = (dirID: currentDirID, timestamp: Date())
        }

        return (volumeID, currentDirID, components.last!)
    }

    // MARK: - SMBBackend Protocol

    public func listShares() async throws -> [SMBShareInfo] {
        let volumes = try await client.getVolumes()
        return volumes.map { SMBShareInfo(name: $0.name, type: .disk) }
    }

    public func create(
        path smbPath: SMBPath,
        disposition: SMB2CreateDisposition,
        isDirectory: Bool,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        let normalizedPath = smbPath.cacheKey

        // Block .DS_Store and other system files
        if isBlockedPath(normalizedPath) {
            throw NTStatus.accessDenied
        }

        // Handle AppleDouble paths - open and create operations are allowed
        if ClassicMacPath.isAppleDouble(normalizedPath) {
            let basePath = ClassicMacPath.basePathFromAppleDouble(normalizedPath)
            let appleDoubleFilename = normalizedPath.split(separator: "/").last.map(String.init) ?? normalizedPath
            let baseSmbPath = SMBPath(components: basePath.isEmpty ? [] : basePath.split(separator: "/").map(String.init))

            // Check if base file exists
            var baseFileExists = false
            var baseFileInfo: AFPFileInfo?
            do {
                let (volumeID, dirID, filename) = try await resolvePath(baseSmbPath)
                baseFileInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                baseFileExists = true
            } catch {
                baseFileExists = false
            }

            switch disposition {
            case .open:
                // Open existing AppleDouble - base file must exist
                guard baseFileExists else {
                    throw NTStatus.objectNameNotFound
                }
                // Use AppleDoubleHelper cache for file info
                do {
                    let (volumeID, dirID, filename) = try await resolvePath(baseSmbPath)
                    guard let fileInfo = try await appleDoubleHelper.getAppleDoubleFileInfo(
                        volumeID: volumeID,
                        directoryID: dirID,
                        filename: filename
                    ) else {
                        throw NTStatus.objectNameNotFound
                    }
                    return SMBFileInfoResponse(
                        fileName: appleDoubleFilename,
                        isDirectory: false,
                        size: UInt64(fileInfo.size),
                        createdAt: fileInfo.creationDate,
                        modifiedAt: fileInfo.modificationDate
                    )
                } catch let error as NTStatus {
                    throw error
                } catch {
                    throw NTStatus.objectNameNotFound
                }

            case .create, .openIf, .overwrite, .overwriteIf, .supersede:
                // For write operations, base file must exist (we write metadata TO the base file)
                guard baseFileExists, let info = baseFileInfo else {
                    throw NTStatus.objectNameNotFound
                }

                // Clear any existing write buffer for this path
                appleDoubleWriteBuffer.removeValue(forKey: normalizedPath)

                // Return synthesized info for the AppleDouble file
                // Calculate expected size (will be updated during writes)
                let currentSize = AppleDouble.calculatedSize(
                    finderInfoLength: 32,
                    resourceForkLength: Int64(info.resourceForkLength)
                )

                return SMBFileInfoResponse(
                    fileName: appleDoubleFilename,
                    isDirectory: false,
                    size: UInt64(currentSize),
                    createdAt: info.creationDate ?? Self.epochDate,
                    modifiedAt: info.modificationDate ?? Self.epochDate
                )
            }
        }

        // Special case: root directory always exists
        if normalizedPath.isEmpty {
            return SMBFileInfoResponse(
                fileName: "",
                isDirectory: true,
                size: 0,
                createdAt: rootTimestamp,
                modifiedAt: rootTimestamp
            )
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath)

        // Check if file/directory exists (always fetch fresh metadata)
        var fileExists = false
        var existingInfo: AFPFileInfo?

        do {
            existingInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            fileExists = true
        } catch let error as AFPError {
            // Object not found is expected for create operations
            if case .afpError(let code, _) = error {
                if code == -5018 || code == -5019 {  // objectNotFound
                    fileExists = false
                } else {
                    throw mapAFPError(error)
                }
            } else {
                throw mapAFPError(error)
            }
        }

        // Handle disposition
        switch disposition {
        case .open:  // FILE_OPEN - must exist
            guard fileExists, let info = existingInfo else {
                throw NTStatus.objectNameNotFound
            }
            return mapAFPToSMB(info, path: normalizedPath)

        case .create:  // FILE_CREATE - must not exist
            guard !fileExists else {
                throw NTStatus.objectNameCollision
            }
            if isDirectory {
                _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
            } else {
                try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
            }
            let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            return mapAFPToSMB(newInfo, path: normalizedPath)

        case .openIf:  // FILE_OPEN_IF - open if exists, create if not
            if fileExists, let info = existingInfo {
                return mapAFPToSMB(info, path: normalizedPath)
            }
            if isDirectory {
                _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
            } else {
                try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
            }
            let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            return mapAFPToSMB(newInfo, path: normalizedPath)

        case .overwrite:  // FILE_OVERWRITE - must exist, truncate
            guard fileExists else {
                throw NTStatus.objectNameNotFound
            }
            // Delete and recreate to truncate
            try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
            try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
            let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            return mapAFPToSMB(newInfo, path: normalizedPath)

        case .overwriteIf:  // FILE_OVERWRITE_IF - create or truncate
            if fileExists {
                try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
            }
            try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
            let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            return mapAFPToSMB(newInfo, path: normalizedPath)

        case .supersede:  // FILE_SUPERSEDE - delete and recreate
            if fileExists {
                try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
            }
            if isDirectory {
                _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
            } else {
                try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
            }
            let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            return mapAFPToSMB(newInfo, path: normalizedPath)
        }
    }

    public func close(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        let normalizedPath = smbPath.cacheKey

        // Flush any pending AppleDouble writes
        if ClassicMacPath.isAppleDouble(normalizedPath) {
            if let buffer = appleDoubleWriteBuffer.removeValue(forKey: normalizedPath) {
                // Try to commit any remaining buffered data
                if let parsed = AppleDouble.parse(buffer) {
                    try await commitAppleDouble(
                        normalizedPath: normalizedPath,
                        parsed: parsed
                    )
                    logger.debug("Flushed AppleDouble write buffer on close for '\(normalizedPath)'")
                }
            }
        }

        // AFP doesn't have an explicit close for files opened via getFileDirParams
        // Forks are closed after each read/write operation
    }

    public func read(
        path smbPath: SMBPath,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        let normalizedPath = smbPath.cacheKey

        // Handle AppleDouble reads - synthesize from AFP metadata via helper
        if ClassicMacPath.isAppleDouble(normalizedPath) {
            let basePath = ClassicMacPath.basePathFromAppleDouble(normalizedPath)
            let baseSmbPath = SMBPath(components: basePath.isEmpty ? [] : basePath.split(separator: "/").map(String.init))
            let (volumeID, dirID, filename) = try await resolvePath(baseSmbPath)

            // Use AppleDoubleHelper to read/synthesize (handles caching internally)
            guard let appleDouble = try await appleDoubleHelper.readAppleDouble(
                volumeID: volumeID,
                directoryID: dirID,
                filename: filename
            ) else {
                // File has no metadata - return empty
                throw NTStatus.objectNameNotFound
            }

            // Return requested range
            let start = min(Int(offset), appleDouble.count)
            let end = min(start + Int(length), appleDouble.count)
            return appleDouble.subdata(in: start..<end)
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath)

        // Use cached fork reference to avoid repeated open/close cycles
        // Check for cached open fork
        let forkRef: UInt16
        if let cached = openForkCache[normalizedPath],
           Date().timeIntervalSince(cached.timestamp) < openForkCacheMaxAge {
            forkRef = cached.forkRef
            logger.debug("Fork cache HIT: '\(normalizedPath)' forkRef=\(forkRef)")
        } else {
            // Close expired fork if exists
            if let expired = openForkCache[normalizedPath] {
                logger.debug("Fork cache EXPIRED: '\(normalizedPath)' closing forkRef=\(expired.forkRef)")
                try? await client.closeFork(expired.forkRef)
                openForkCache.removeValue(forKey: normalizedPath)
            }

            // Evict oldest fork if at capacity
            if openForkCache.count >= openForkCacheMaxCount {
                if let oldest = openForkCache.min(by: { $0.value.timestamp < $1.value.timestamp }) {
                    logger.debug("Fork cache EVICT: '\(oldest.key)' closing forkRef=\(oldest.value.forkRef)")
                    try? await client.closeFork(oldest.value.forkRef)
                    openForkCache.removeValue(forKey: oldest.key)
                }
            }

            // Open new fork and cache it
            forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                resourceFork: false,
                accessMode: .read
            )
            openForkCache[normalizedPath] = (forkRef: forkRef, volumeID: volumeID, dirID: dirID, filename: filename, timestamp: Date())
            logger.debug("Fork cache MISS: '\(normalizedPath)' opened forkRef=\(forkRef)")
        }

        // Update timestamp on access
        if var cached = openForkCache[normalizedPath] {
            cached.timestamp = Date()
            openForkCache[normalizedPath] = cached
        }

        // Read in chunks if needed (AFP has packet size limits)
        var data = Data()
        var currentOffset = offset
        var remaining = length
        let chunkSize = AFPConstants.readChunkSize

        while remaining > 0 {
            let requestSize = min(UInt32(chunkSize), remaining)
            let chunk = try await client.read(
                forkRefNum: forkRef,
                offset: Int32(truncatingIfNeeded: currentOffset),
                length: Int32(requestSize)
            )

            if chunk.isEmpty {
                break  // EOF
            }

            data.append(chunk)
            currentOffset += UInt64(chunk.count)
            remaining -= UInt32(chunk.count)

            // Don't break on chunk.count < requestSize - ATP limits response to ~4608 bytes
            // Keep reading until we get empty chunk (EOF) or remaining reaches 0
        }

        return data
    }

    public func write(
        path smbPath: SMBPath,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        let normalizedPath = smbPath.cacheKey

        // Block .DS_Store and other system files
        if isBlockedPath(normalizedPath) {
            throw NTStatus.accessDenied
        }

        // Handle AppleDouble writes - buffer data and write to base file's metadata/resource fork
        if ClassicMacPath.isAppleDouble(normalizedPath) {
            return try await writeAppleDouble(
                path: smbPath,
                normalizedPath: normalizedPath,
                offset: offset,
                data: data,
                tree: tree
            )
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath)

        // Open data fork for writing
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: dirID,
            path: filename,
            resourceFork: false,
            accessMode: .write
        )

        defer {
            Task {
                try? await client.flushFork(forkRef)
                try? await client.closeFork(forkRef)
            }
        }

        // Write in chunks for Classic Mac compatibility
        var currentOffset = offset
        let chunkSize = AFPConstants.writeChunkSize
        var totalWritten: UInt32 = 0

        var remainingData = data
        while !remainingData.isEmpty {
            let writeSize = min(chunkSize, remainingData.count)
            let chunk = remainingData.prefix(writeSize)

            _ = try await client.write(
                forkRefNum: forkRef,
                offset: Int32(truncatingIfNeeded: currentOffset),
                data: Data(chunk)
            )

            currentOffset += UInt64(writeSize)
            totalWritten += UInt32(writeSize)
            remainingData = remainingData.dropFirst(writeSize)
        }

        // Invalidate caches since file changed
        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: normalizedPath)

        return totalWritten
    }

    /// Write AppleDouble data to base file's FinderInfo and resource fork
    /// Buffers incoming data and commits when we have a complete AppleDouble structure
    private func writeAppleDouble(
        path smbPath: SMBPath,
        normalizedPath: String,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        // Get or create buffer for this path
        var buffer = appleDoubleWriteBuffer[normalizedPath] ?? Data()

        // Handle writes at different offsets
        // Extend buffer if needed
        let requiredSize = Int(offset) + data.count
        if buffer.count < requiredSize {
            buffer.append(Data(count: requiredSize - buffer.count))
        }

        // Write data at offset
        let startIndex = buffer.startIndex + Int(offset)
        let endIndex = startIndex + data.count
        buffer.replaceSubrange(startIndex..<endIndex, with: data)

        appleDoubleWriteBuffer[normalizedPath] = buffer

        // Try to parse and commit if we have enough data
        // AppleDouble minimum header is 26 bytes (magic + version + filler + numEntries)
        if buffer.count >= 26 {
            // Check if we have a valid AppleDouble header
            if let parsed = AppleDouble.parse(buffer) {
                // We have a complete AppleDouble - commit to AFP
                try await commitAppleDouble(
                    normalizedPath: normalizedPath,
                    parsed: parsed
                )
            }
        }

        return UInt32(data.count)
    }

    /// Commit parsed AppleDouble data to the base file's AFP metadata and resource fork
    private func commitAppleDouble(
        normalizedPath: String,
        parsed: AppleDouble.ParsedData
    ) async throws {
        let basePath = ClassicMacPath.basePathFromAppleDouble(normalizedPath)
        let baseSmbPath = SMBPath(components: basePath.isEmpty ? [] : basePath.split(separator: "/").map(String.init))
        let (volumeID, dirID, filename) = try await resolvePath(baseSmbPath)

        // Write FinderInfo if present (32 bytes)
        if let finderInfoData = parsed.finderInfo, finderInfoData.count >= 32 {
            let finderInfo = FinderInfo(data: finderInfoData.prefix(32))
            try await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                finderInfo: finderInfo
            )
            logger.debug("Wrote FinderInfo from AppleDouble for '\(basePath)'")
        }

        // Write resource fork if present and non-empty
        if let resourceFork = parsed.resourceFork, !resourceFork.isEmpty {
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: dirID,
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

            // Write resource fork in chunks
            var currentOffset: UInt64 = 0
            let chunkSize = AFPConstants.writeChunkSize
            var remainingData = resourceFork

            while !remainingData.isEmpty {
                let writeSize = min(chunkSize, remainingData.count)
                let chunk = remainingData.prefix(writeSize)

                _ = try await client.write(
                    forkRefNum: forkRef,
                    offset: Int32(truncatingIfNeeded: currentOffset),
                    data: Data(chunk)
                )

                currentOffset += UInt64(writeSize)
                remainingData = remainingData.dropFirst(writeSize)
            }

            logger.debug("Wrote \(resourceFork.count) bytes to resource fork from AppleDouble for '\(basePath)'")
        }

        // Invalidate caches for the base file since its metadata changed
        await appleDoubleHelper.invalidateCache(path: basePath)
        directoryCache.invalidate(path: basePath)
    }

    public func getFileInfo(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        let normalizedPath = smbPath.cacheKey

        // Special case: root directory
        if normalizedPath.isEmpty {
            return SMBFileInfoResponse(
                fileName: "",
                isDirectory: true,
                size: 0,
                createdAt: rootTimestamp,
                modifiedAt: rootTimestamp
            )
        }

        // Handle AppleDouble paths - synthesize info from base file using cache
        if ClassicMacPath.isAppleDouble(normalizedPath) {
            let basePath = ClassicMacPath.basePathFromAppleDouble(normalizedPath)
            let appleDoubleFilename = normalizedPath.split(separator: "/").last.map(String.init) ?? normalizedPath

            do {
                let baseSmbPath = SMBPath(components: basePath.isEmpty ? [] : basePath.split(separator: "/").map(String.init))
                let (volumeID, dirID, filename) = try await resolvePath(baseSmbPath)

                // Use AppleDoubleHelper cache for file info
                guard let fileInfo = try await appleDoubleHelper.getAppleDoubleFileInfo(
                    volumeID: volumeID,
                    directoryID: dirID,
                    filename: filename
                ) else {
                    // File has no metadata - AppleDouble doesn't exist
                    throw NTStatus.objectNameNotFound
                }

                return SMBFileInfoResponse(
                    fileName: appleDoubleFilename,
                    isDirectory: false,
                    size: UInt64(fileInfo.size),
                    createdAt: fileInfo.creationDate,
                    modifiedAt: fileInfo.modificationDate
                )
            } catch let error as NTStatus {
                throw error
            } catch {
                // Base file doesn't exist - AppleDouble doesn't exist either
                throw NTStatus.objectNameNotFound
            }
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        return mapAFPToSMB(info, path: normalizedPath)
    }

    public func queryDirectory(
        path smbPath: SMBPath,
        pattern: String,
        startIndex: Int,
        maxEntries: Int,
        tree: SMBTreeConnection
    ) async throws -> [SMBDirectoryEntry] {
        let normalizedPath = smbPath.cacheKey

        // Handle AppleDouble pattern queries
        // macOS Finder queries for "._*" patterns to find metadata files
        if pattern != "*" && ClassicMacPath.isAppleDouble(pattern) {
            // For AppleDouble pattern queries, look up the base file using cache
            let basePath = ClassicMacPath.basePathFromAppleDouble(pattern)
            let fullBasePath = normalizedPath.isEmpty ? basePath : "\(normalizedPath)/\(basePath)"
            let baseSmbPath = SMBPath(components: fullBasePath.isEmpty ? [] : fullBasePath.split(separator: "/").map(String.init))

            do {
                let (volumeID, dirID, filename) = try await resolvePath(baseSmbPath)

                // Use AppleDoubleHelper cache for file info (includes nodeID)
                if let fileInfo = try await appleDoubleHelper.getAppleDoubleFileInfo(
                    volumeID: volumeID,
                    directoryID: dirID,
                    filename: filename
                ) {
                    return [SMBDirectoryEntry(
                        fileName: pattern,
                        fileId: UInt64(fileInfo.nodeID) | 0x80000000,  // Mark as AppleDouble
                        isDirectory: false,
                        size: UInt64(fileInfo.size),
                        createdAt: fileInfo.creationDate,
                        modifiedAt: fileInfo.modificationDate
                    )]
                }
            } catch {
                // Base file not found - AppleDouble doesn't exist
            }
            return []
        }

        // Get directory ID
        let volumeID = try getDefaultVolumeID()
        var dirID: UInt32 = 2  // Root

        if !normalizedPath.isEmpty {
            let (_, parentDirID, filename) = try await resolvePath(smbPath)
            if filename.isEmpty {
                dirID = parentDirID
            } else {
                // Look up the directory to get its ID
                let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: parentDirID, path: filename)
                guard info.isDirectory else {
                    throw NTStatus.notADirectory
                }
                dirID = info.nodeID
            }
        }

        // Optimization: if pattern is a specific filename (no wildcards), use cache or getFileDirParams
        // instead of enumerating the entire directory. This avoids fetching all files just to
        // return one.
        let isSpecificFile = !pattern.isEmpty && pattern != "*" && !pattern.contains("*") && !pattern.contains("?")

        if isSpecificFile && pattern != "." && pattern != ".." {
            // Check directory enumeration cache first
            if let cached = directoryCache.getWithMtime(dirPath: normalizedPath, fileName: pattern) {
                if !cached.isExpired {
                    // Cache hit within TTL - return immediately
                    logger.debug("DirCache HIT (fresh): \(normalizedPath)/\(pattern)")
                    return [cached.entry]
                }

                // TTL expired - fetch fresh mtime to validate
                do {
                    let afpEntry = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: pattern)
                    let currentMtime = afpEntry.modificationDate ?? Self.epochDate

                    if currentMtime == cached.mtime {
                        // mtime unchanged - refresh TTL and return cached
                        logger.debug("DirCache HIT (mtime valid): \(normalizedPath)/\(pattern)")
                        directoryCache.refreshTTL(dirPath: normalizedPath, fileName: pattern)
                        return [cached.entry]
                    }

                    // mtime changed - update cache with fresh data
                    logger.debug("DirCache STALE (mtime changed): \(normalizedPath)/\(pattern)")
                    let entry = buildSMBDirectoryEntry(from: afpEntry, pattern: pattern)
                    directoryCache.update(dirPath: normalizedPath, fileName: pattern, entry: entry)

                    // Pre-populate directory ID cache for subdirectories
                    if afpEntry.isDirectory {
                        let volumeName = defaultVolumeName ?? ""
                        let cleanName = ClassicMacPath.sanitizeFilename(afpEntry.name)
                        let entryPath = normalizedPath.isEmpty ? (cleanName.isEmpty ? pattern : cleanName) : "\(normalizedPath)/\(cleanName.isEmpty ? pattern : cleanName)"
                        let dirCacheKey = "\(volumeName)/\(entryPath)"
                        dirIDCache[dirCacheKey] = (dirID: afpEntry.nodeID, timestamp: Date())
                    }

                    return [entry]
                } catch {
                    // File not found - remove from cache and return empty
                    directoryCache.invalidate(path: normalizedPath.isEmpty ? pattern : "\(normalizedPath)/\(pattern)")
                    return []
                }
            }

            // Cache miss - look up from AFP
            logger.debug("DirCache MISS: \(normalizedPath)/\(pattern)")
            do {
                let afpEntry = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: pattern)
                let entry = buildSMBDirectoryEntry(from: afpEntry, pattern: pattern)

                // Update cache with the fresh entry
                directoryCache.update(dirPath: normalizedPath, fileName: pattern, entry: entry)

                // Pre-populate directory ID cache for subdirectories
                if afpEntry.isDirectory {
                    let volumeName = defaultVolumeName ?? ""
                    let cleanName = ClassicMacPath.sanitizeFilename(afpEntry.name)
                    let entryPath = normalizedPath.isEmpty ? (cleanName.isEmpty ? pattern : cleanName) : "\(normalizedPath)/\(cleanName.isEmpty ? pattern : cleanName)"
                    let dirCacheKey = "\(volumeName)/\(entryPath)"
                    dirIDCache[dirCacheKey] = (dirID: afpEntry.nodeID, timestamp: Date())
                }

                return [entry]
            } catch {
                // File not found
                return []
            }
        }

        // Enumerate directory (for wildcard patterns or "*")
        let entries = try await client.enumerate(volumeID: volumeID, directoryID: dirID)

        // Build result list
        var allEntries: [SMBDirectoryEntry] = []

        // Only add . and .. entries when pattern is "*" or matches them
        if pattern == "*" || matchesPattern(".", pattern: pattern) {
            allEntries.append(SMBDirectoryEntry(
                fileName: ".",
                fileId: UInt64(dirID),
                isDirectory: true,
                size: 0,
                createdAt: rootTimestamp,
                modifiedAt: rootTimestamp
            ))
        }
        if pattern == "*" || matchesPattern("..", pattern: pattern) {
            allEntries.append(SMBDirectoryEntry(
                fileName: "..",
                fileId: 0,
                isDirectory: true,
                size: 0,
                createdAt: rootTimestamp,
                modifiedAt: rootTimestamp
            ))
        }

        // Add actual entries
        for afpEntry in entries {
            // Skip hidden control characters in filenames
            let cleanName = ClassicMacPath.sanitizeFilename(afpEntry.name)
            if cleanName.isEmpty { continue }

            // Pattern matching (basic * wildcard support)
            if pattern != "*" && !matchesPattern(cleanName, pattern: pattern) {
                continue
            }

            // Extract AAPL metadata from AFP file info
            let finderInfoData = afpEntry.finderInfo?.data ?? Data(count: 16)
            let resourceForkSize = UInt64(afpEntry.resourceForkLength)

            // Calculate UNIX mode from AFP attributes
            // Default: readable (0o444 for files, 0o555 for directories)
            let unixMode: UInt16 = afpEntry.isDirectory ? 0o755 : 0o644

            let entry = SMBDirectoryEntry(
                fileName: cleanName,
                fileId: UInt64(afpEntry.nodeID),
                isDirectory: afpEntry.isDirectory,
                size: UInt64(afpEntry.dataForkLength),
                createdAt: afpEntry.creationDate ?? Self.epochDate,
                modifiedAt: afpEntry.modificationDate ?? Self.epochDate,
                resourceForkSize: resourceForkSize,
                finderInfo: finderInfoData,
                unixMode: unixMode
            )
            allEntries.append(entry)

            // Pre-populate directory ID cache for subdirectories
            // This avoids getFileDirParams calls when navigating into these directories
            if afpEntry.isDirectory {
                let volumeName = defaultVolumeName ?? ""
                let entryPath = normalizedPath.isEmpty ? cleanName : "\(normalizedPath)/\(cleanName)"
                let dirCacheKey = "\(volumeName)/\(entryPath)"
                dirIDCache[dirCacheKey] = (dirID: afpEntry.nodeID, timestamp: Date())
            }
        }

        // Populate directory enumeration cache from wildcard enumeration
        // This allows subsequent single-file QUERY_DIRECTORY calls to use cached data
        if pattern == "*" {
            directoryCache.populate(dirPath: normalizedPath, entries: allEntries)
            logger.debug("DirCache populated: \(allEntries.count - 2) entries for '\(normalizedPath.isEmpty ? "/" : normalizedPath)'")  // -2 for . and ..
        }

        // Apply pagination
        let endIndex = min(startIndex + maxEntries, allEntries.count)
        if startIndex >= allEntries.count {
            return []
        }
        return Array(allEntries[startIndex..<endIndex])
    }

    public func delete(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath)

        // Close any cached fork for this file before deleting
        if let fork = openForkCache.removeValue(forKey: normalizedPath) {
            try? await client.closeFork(fork.forkRef)
        }

        try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)

        // Invalidate caches for deleted file
        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: normalizedPath)
    }

    public func rename(
        oldPath fromPath: SMBPath,
        newPath toPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        let (volumeID, fromDirID, fromFilename) = try await resolvePath(fromPath)

        // Close any cached fork for the source file before renaming
        if let fork = openForkCache.removeValue(forKey: fromPath.cacheKey) {
            try? await client.closeFork(fork.forkRef)
        }

        // Get new name from destination path
        let newName = toPath.filename

        try await client.rename(
            volumeID: volumeID,
            directoryID: fromDirID,
            oldPath: fromFilename,
            newName: newName
        )

        // Invalidate caches for renamed file (both old and new paths)
        await appleDoubleHelper.invalidateCache(path: fromPath.cacheKey)
        directoryCache.invalidate(path: fromPath.cacheKey)
        directoryCache.invalidate(path: toPath.cacheKey)
    }

    public func setFileInfo(
        path smbPath: SMBPath,
        info: SMBFileInfoResponse,
        tree: SMBTreeConnection
    ) async throws {
        // AFP setFileDirParams can set FinderInfo, dates, etc.
        // For now, this is a no-op as we don't have the full mapping
        logger.debug("setFileInfo not fully implemented for path: \(smbPath.cacheKey)")
    }

    public func setFileTimestamps(
        path smbPath: SMBPath,
        creationTime: Date?,
        modificationTime: Date?,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        let normalizedPath = smbPath.cacheKey
        if normalizedPath.isEmpty {
            return  // Can't modify root timestamps
        }

        // Skip if no timestamps to set
        guard creationTime != nil || modificationTime != nil else {
            return
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath)

        try await client.setFileDirParams(
            volumeID: volumeID,
            directoryID: dirID,
            path: filename,
            creationDate: creationTime,
            modificationDate: modificationTime
        )

        // Invalidate caches since file metadata changed
        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: normalizedPath)

        logger.debug("Set timestamps for '\(normalizedPath)'")
    }

    public func truncateFile(
        path smbPath: SMBPath,
        newSize: UInt64,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath)

        // Close any cached fork first (it might be open for reading)
        if let fork = openForkCache.removeValue(forKey: normalizedPath) {
            try? await client.closeFork(fork.forkRef)
        }

        // Open the data fork for writing
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: dirID,
            path: filename,
            resourceFork: false,
            accessMode: .write
        )

        defer {
            Task {
                try? await client.flushFork(forkRef)
                try? await client.closeFork(forkRef)
            }
        }

        // Use FPSetForkParms to set the fork length
        try await client.setForkParams(forkRef, length: Int64(newSize))

        logger.debug("Truncated '\(normalizedPath)' to \(newSize) bytes")

        // Invalidate caches since file size changed
        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: normalizedPath)
    }

    // MARK: - Extended Attributes (Classic Mac Metadata)

    public func getExtendedAttribute(
        path smbPath: SMBPath,
        name: String,
        tree: SMBTreeConnection
    ) async throws -> Data? {
        let normalizedPath = smbPath.cacheKey

        if normalizedPath.isEmpty {
            return nil  // Root doesn't have extended attributes
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        switch name {
        case ClassicMacAttribute.finderInfo:
            return info.finderInfo?.data
        default:
            return nil
        }
    }

    public func setExtendedAttribute(
        path smbPath: SMBPath,
        name: String,
        value: Data,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath)

        switch name {
        case ClassicMacAttribute.finderInfo:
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
            // Invalidate caches since FinderInfo changed
            await appleDoubleHelper.invalidateCache(path: normalizedPath)
            directoryCache.invalidate(path: normalizedPath)
            logger.debug("Set FinderInfo for '\(normalizedPath)'")
        default:
            logger.debug("Unsupported extended attribute: \(name)")
        }
    }

    public func listExtendedAttributes(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> [String] {
        let normalizedPath = smbPath.cacheKey

        if normalizedPath.isEmpty {
            return []
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        var attrs: [String] = []

        // Check if file has FinderInfo
        if let finderInfo = info.finderInfo, !finderInfo.data.allSatisfy({ $0 == 0 }) {
            attrs.append(ClassicMacAttribute.finderInfo)
        }

        return attrs
    }

    // MARK: - Alternate Data Streams (Resource Fork, AFP_AfpInfo)

    public func readStream(
        path smbPath: SMBPath,
        streamName: String,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        // Handle AFP_AfpInfo stream - synthesize 60-byte metadata
        if streamName == ClassicMacAttribute.afpInfoStream {
            return try await readAfpInfoStream(path: smbPath, offset: offset, length: length, tree: tree)
        }

        // Only support resource fork stream
        guard streamName == ClassicMacAttribute.resourceForkStream ||
              streamName == ClassicMacAttribute.resourceForkStreamAlt else {
            throw NTStatus.objectNameNotFound
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath)

        // Open resource fork
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: dirID,
            path: filename,
            resourceFork: true,
            accessMode: .read
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        // Read resource fork
        var data = Data()
        var currentOffset = offset
        var remaining = length
        let chunkSize = AFPConstants.readChunkSize

        while remaining > 0 {
            let requestSize = min(UInt32(chunkSize), remaining)
            let chunk = try await client.read(
                forkRefNum: forkRef,
                offset: Int32(truncatingIfNeeded: currentOffset),
                length: Int32(requestSize)
            )

            if chunk.isEmpty { break }  // True EOF

            data.append(chunk)
            currentOffset += UInt64(chunk.count)
            remaining -= UInt32(chunk.count)
            // Don't break on chunk.count < requestSize - ATP limits response to ~4608 bytes
            // Keep reading until we get empty chunk (EOF) or remaining reaches 0
        }

        return data
    }

    /// Read AFP_AfpInfo stream - synthesize 60-byte metadata from FinderInfo
    private func readAfpInfoStream(
        path smbPath: SMBPath,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        // Fetch fresh file info
        let (volumeID, dirID, filename) = try await resolvePath(smbPath)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        // Build AFP_AfpInfo structure (60 bytes) using shared utility
        let afpInfoStream = AFPInfoStream(
            fileID: UInt32(info.nodeID),
            finderInfo: info.finderInfo?.data
        )
        let afpInfo = afpInfoStream.serialize()

        // Return requested range
        let start = min(Int(offset), afpInfo.count)
        let end = min(start + Int(length), afpInfo.count)
        return afpInfo.subdata(in: start..<end)
    }

    // buildAfpInfo replaced by AFPInfoStream from Utilities module

    public func writeStream(
        path smbPath: SMBPath,
        streamName: String,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        // Handle AFP_AfpInfo stream - parse and update FinderInfo
        if streamName == ClassicMacAttribute.afpInfoStream {
            return try await writeAfpInfoStream(path: smbPath, offset: offset, data: data, tree: tree)
        }

        // Only support resource fork stream
        guard streamName == ClassicMacAttribute.resourceForkStream ||
              streamName == ClassicMacAttribute.resourceForkStreamAlt else {
            throw NTStatus.objectNameNotFound
        }

        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath)

        // Open resource fork for writing
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: dirID,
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
        let chunkSize = AFPConstants.writeChunkSize
        var totalWritten: UInt32 = 0

        var remainingData = data
        while !remainingData.isEmpty {
            let writeSize = min(chunkSize, remainingData.count)
            let chunk = remainingData.prefix(writeSize)

            _ = try await client.write(
                forkRefNum: forkRef,
                offset: Int32(truncatingIfNeeded: currentOffset),
                data: Data(chunk)
            )

            currentOffset += UInt64(writeSize)
            totalWritten += UInt32(writeSize)
            remainingData = remainingData.dropFirst(writeSize)
        }

        // Invalidate caches since resource fork changed
        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: normalizedPath)

        return totalWritten
    }

    /// Write AFP_AfpInfo stream - parse 60-byte metadata and update FinderInfo
    private func writeAfpInfoStream(
        path smbPath: SMBPath,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        // AFP_AfpInfo is 60 bytes; we need at least the FinderInfo portion (offset 16, 32 bytes)
        // For partial writes, we need to handle the offset
        guard data.count > 0 else {
            return 0
        }

        let normalizedPath = smbPath.cacheKey

        // Resolve path once (used for both reading existing info and writing)
        let (volumeID, dirID, filename) = try await resolvePath(smbPath)

        // Read existing AFP_AfpInfo if doing partial write
        var fullData: Data
        if offset > 0 || data.count < 60 {
            // Get existing info to merge (fetch fresh metadata)
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            // Use AFPInfoStream to build the current state
            let currentStream = AFPInfoStream(
                fileID: UInt32(info.nodeID),
                finderInfo: info.finderInfo?.data
            )
            fullData = currentStream.serialize()
        } else {
            fullData = Data(count: 60)
        }

        // Apply the write at the specified offset
        let writeStart = Int(offset)
        let writeEnd = min(writeStart + data.count, 60)
        if writeStart < 60 {
            let rangeStart = fullData.startIndex + writeStart
            let rangeEnd = fullData.startIndex + writeEnd
            fullData.replaceSubrange(rangeStart..<rangeEnd, with: data.prefix(writeEnd - writeStart))
        }

        // Extract FinderInfo from offset 16, 32 bytes
        guard fullData.count >= 48 else {  // 16 + 32 = 48 minimum for FinderInfo
            logger.warning("AFP_AfpInfo too short to contain FinderInfo: \(fullData.count) bytes")
            return UInt32(data.count)
        }

        let finderInfoData = fullData.subdata(in: 16..<48)
        let finderInfo = FinderInfo(data: finderInfoData)

        // Update FinderInfo on the AFP server
        try await client.setFileDirParams(
            volumeID: volumeID,
            directoryID: dirID,
            path: filename,
            finderInfo: finderInfo
        )

        // Invalidate caches since FinderInfo changed
        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: normalizedPath)

        logger.debug("Updated FinderInfo for '\(normalizedPath)' via AFP_AfpInfo stream")
        return UInt32(data.count)
    }

    public func getStreamInfo(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> [(name: String, size: UInt64)] {
        let normalizedPath = smbPath.cacheKey

        if normalizedPath.isEmpty {
            return []  // Root doesn't have streams
        }

        // Fetch fresh file info
        let (volumeID, dirID, filename) = try await resolvePath(smbPath)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        return buildStreamInfo(from: info)
    }

    private nonisolated func buildStreamInfo(from info: AFPFileInfo) -> [(name: String, size: UInt64)] {
        var streams: [(name: String, size: UInt64)] = []

        // Data fork (unnamed stream)
        streams.append((name: "::$DATA", size: UInt64(info.dataForkLength)))

        // Resource fork (if present)
        if info.resourceForkLength > 0 {
            streams.append((name: ":\(ClassicMacAttribute.resourceForkStream):$DATA", size: UInt64(info.resourceForkLength)))
        }

        // AFP_AfpInfo stream (always 60 bytes) - contains FinderInfo metadata
        // macOS Finder uses this stream to access/modify FinderInfo
        streams.append((name: ":\(ClassicMacAttribute.afpInfoStream):$DATA", size: 60))

        return streams
    }

    // MARK: - Helpers

    /// Check if a path should be blocked (e.g., .DS_Store)
    private nonisolated func isBlockedPath(_ path: String) -> Bool {
        let filename = path.split(separator: "/").last.map(String.init) ?? path
        let lowercased = filename.lowercased()
        return lowercased == ".ds_store"
    }

    // MARK: - AppleDouble Path Helpers
    // Now using ClassicMacPath from Utilities module

    private nonisolated func mapAFPToSMB(_ info: AFPFileInfo, path: String) -> SMBFileInfoResponse {
        return SMBFileInfoResponse(
            fileName: ClassicMacPath.sanitizeFilename(info.name),
            isDirectory: info.isDirectory,
            size: UInt64(info.dataForkLength),
            createdAt: info.creationDate ?? Self.epochDate,
            modifiedAt: info.modificationDate ?? Self.epochDate
        )
    }

    /// Build an SMBDirectoryEntry from AFP file info
    /// Used by directory enumeration and single-file queries
    private nonisolated func buildSMBDirectoryEntry(from afpEntry: AFPFileInfo, pattern: String? = nil) -> SMBDirectoryEntry {
        let cleanName = ClassicMacPath.sanitizeFilename(afpEntry.name)
        let finderInfoData = afpEntry.finderInfo?.data ?? Data(count: 16)
        let resourceForkSize = UInt64(afpEntry.resourceForkLength)
        let unixMode: UInt16 = afpEntry.isDirectory ? 0o755 : 0o644

        // Use pattern as filename if cleanName is empty (preserves original query)
        let fileName: String
        if let pattern = pattern, cleanName.isEmpty {
            fileName = pattern
        } else {
            fileName = cleanName
        }

        return SMBDirectoryEntry(
            fileName: fileName,
            fileId: UInt64(afpEntry.nodeID),
            isDirectory: afpEntry.isDirectory,
            size: UInt64(afpEntry.dataForkLength),
            createdAt: afpEntry.creationDate ?? Self.epochDate,
            modifiedAt: afpEntry.modificationDate ?? Self.epochDate,
            resourceForkSize: resourceForkSize,
            finderInfo: finderInfoData,
            unixMode: unixMode
        )
    }

    /// Simple pattern matching for directory queries
    /// Supports * (match any characters) and ? (match single character)
    private nonisolated func matchesPattern(_ name: String, pattern: String) -> Bool {
        // Handle common patterns
        if pattern == "*" { return true }
        if pattern == "*.*" { return name.contains(".") }

        // If no wildcards, do exact case-insensitive match
        if !pattern.contains("*") && !pattern.contains("?") {
            return name.lowercased() == pattern.lowercased()
        }

        // Convert SMB wildcard pattern to simple recursive matching
        return wildcardMatch(name.lowercased(), pattern.lowercased())
    }

    /// Recursive wildcard matching for * and ? patterns
    private nonisolated func wildcardMatch(_ str: String, _ pattern: String) -> Bool {
        var si = str.startIndex
        var pi = pattern.startIndex

        var starIdx: String.Index? = nil
        var matchIdx = str.startIndex

        while si < str.endIndex {
            if pi < pattern.endIndex && (pattern[pi] == "?" || pattern[pi] == str[si]) {
                si = str.index(after: si)
                pi = pattern.index(after: pi)
            } else if pi < pattern.endIndex && pattern[pi] == "*" {
                starIdx = pi
                matchIdx = si
                pi = pattern.index(after: pi)
            } else if let star = starIdx {
                pi = pattern.index(after: star)
                matchIdx = str.index(after: matchIdx)
                si = matchIdx
            } else {
                return false
            }
        }

        while pi < pattern.endIndex && pattern[pi] == "*" {
            pi = pattern.index(after: pi)
        }

        return pi == pattern.endIndex
    }

    /// Map AFP errors to NTStatus
    private nonisolated func mapAFPError(_ error: AFPError) -> NTStatus {
        switch error {
        case .afpError(let code, _):
            switch code {
            case -5000:  // afpAccessDenied
                return .accessDenied
            case -5018, -5019:  // objectNotFound
                return .objectNameNotFound
            case -5008:  // afpObjectExists
                return .objectNameCollision
            case -5020:  // afpVolLocked
                return .accessDenied
            case -5015:  // afpDirNotEmpty
                return .directoryNotEmpty
            default:
                return .accessDenied
            }
        case .notConnected:
            return .accessDenied
        case .readOnlyMode:
            return .accessDenied
        default:
            return .accessDenied
        }
    }
}
