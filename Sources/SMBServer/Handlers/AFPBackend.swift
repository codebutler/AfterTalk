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

/// SMB backend that proxies operations to an AFP server
/// Maps SMB file operations to AFP protocol commands
public actor AFPBackend: SMBBackend {
    private let logger = Logger(label: "com.classicshare.smb.afp")

    private let client: AFPClient
    private var isConnected = false

    /// Read-only mode: when true, write operations return access denied
    private let readOnly: Bool

    /// Stable timestamp for root directory (avoids Finder thinking root changed)
    private let rootTimestamp = Date()

    /// Epoch fallback for files with missing dates (should not happen if AFP returns dates)
    private static let epochDate = Date(timeIntervalSince1970: 0)

    // Track open volumes: volume name -> volume ID
    private var openVolumes: [String: UInt16] = [:]

    // Cache directory paths to their node IDs to avoid repeated lookups
    // Key format: "VolumeName/path/to/dir"
    private var dirIDCache: [String: UInt32] = [:]

    // Default volume name (first volume opened)
    private var defaultVolumeName: String?
    private var defaultVolumeID: UInt16?

    // Cache file info for resource fork size lookups
    private var fileInfoCache: [String: AFPFileInfo] = [:]

    // Cache built AppleDouble files to avoid re-reading resource forks
    // Key: base file path (without ._), Value: (data, timestamp)
    private var appleDoubleCache: [String: (data: Data, timestamp: Date)] = [:]
    private let appleDoubleCacheMaxAge: TimeInterval = 600  // 10 minute cache

    // Cache directory enumerations to avoid repeated AFP enumerate calls
    // Key: directory ID, Value: (entries, timestamp)
    private var enumerateCache: [UInt32: (entries: [AFPFileInfo], timestamp: Date)] = [:]
    private let enumerateCacheMaxAge: TimeInterval = 300  // 5 minute cache

    // Cache file data to avoid repeated fork open/read/close cycles
    // Key: file path, Value: (data, fileSize, timestamp)
    private var fileDataCache: [String: (data: Data, fileSize: UInt64, timestamp: Date)] = [:]
    private let fileDataCacheMaxAge: TimeInterval = 60  // 1 minute cache
    private let fileDataCacheMaxSize: Int = 512 * 1024  // Only cache files up to 512KB

    // Cache open AFP fork references to avoid repeated open/close cycles
    // Key: file path, Value: (forkRef, volumeID, dirID, filename, timestamp)
    private var openForkCache: [String: (forkRef: UInt16, volumeID: UInt16, dirID: UInt32, filename: String, timestamp: Date)] = [:]
    private let openForkCacheMaxCount: Int = 10  // Max open forks to cache
    private let openForkCacheMaxAge: TimeInterval = 60  // Close forks after 1 minute idle

    // Semaphore state to limit concurrent AFP operations
    // Classic Mac servers are slow and can't handle simultaneous requests
    private let maxConcurrentAFP: Int = 1
    private var currentAFPCount: Int = 0
    private var afpWaiters: [CheckedContinuation<Void, Never>] = []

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

    /// Execute an AFP operation with concurrency limiting
    private func withAFPLimit<T>(_ operation: () async throws -> T) async throws -> T {
        await acquireAFP()
        do {
            let result = try await operation()
            releaseAFP()
            return result
        } catch {
            releaseAFP()
            throw error
        }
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
    private func resolvePath(_ path: String) async throws -> (volumeID: UInt16, directoryID: UInt32, filename: String) {
        let volumeID = try getDefaultVolumeID()
        let volumeName = defaultVolumeName ?? ""

        if path.isEmpty {
            return (volumeID, 2, "")  // Root directory
        }

        // Normalize path: remove leading/trailing slashes
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let components = normalizedPath.split(separator: "/").map(String.init)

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
        if let cachedDirID = dirIDCache[cacheKey] {
            return (volumeID, cachedDirID, components.last!)
        }

        // Traverse to parent directory
        var currentDirID: UInt32 = 2  // Start at root
        var pathSoFar = ""

        for component in parentComponents {
            pathSoFar = pathSoFar.isEmpty ? component : "\(pathSoFar)/\(component)"
            let intermediateCacheKey = "\(volumeName)/\(pathSoFar)"

            // Check cache for this intermediate path
            if let cachedID = dirIDCache[intermediateCacheKey] {
                currentDirID = cachedID
                continue
            }

            // Look up this directory
            let info = try await withAFPLimit {
                try await client.getFileDirParams(volumeID: volumeID, directoryID: currentDirID, path: component)
            }
            guard info.isDirectory else {
                throw NTStatus.objectNameNotFound
            }
            currentDirID = info.nodeID

            // Cache this directory
            dirIDCache[intermediateCacheKey] = currentDirID
        }

        return (volumeID, currentDirID, components.last!)
    }

    // MARK: - SMBBackend Protocol

    public func listShares() async throws -> [SMBShareInfo] {
        let volumes = try await client.getVolumes()
        return volumes.map { SMBShareInfo(name: $0.name, type: .disk) }
    }

    public func create(
        path: String,
        disposition: SMB2CreateDisposition,
        isDirectory: Bool,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        // Normalize path
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        // Block .DS_Store and other system files
        if isBlockedPath(normalizedPath) {
            throw NTStatus.accessDenied
        }

        // Handle AppleDouble paths - open operations are allowed (for reads) but create is blocked
        if isAppleDoublePath(normalizedPath) {
            // For open disposition, check if base file exists and return synthesized info
            if disposition == .open {
                let basePath = basePathFromAppleDouble(normalizedPath)
                let appleDoubleFilename = normalizedPath.split(separator: "/").last.map(String.init) ?? normalizedPath

                // Check cache first
                if let cachedInfo = fileInfoCache[basePath] {
                    logger.debug("AppleDouble CREATE cache HIT: '\(basePath)'")
                    let size = AppleDouble.calculatedSize(
                        finderInfoLength: 32,
                        resourceForkLength: Int64(cachedInfo.resourceForkLength)
                    )
                    return SMBFileInfoResponse(
                        fileName: appleDoubleFilename,
                        isDirectory: false,
                        size: UInt64(size),
                        createdAt: cachedInfo.creationDate ?? Self.epochDate,
                        modifiedAt: cachedInfo.modificationDate ?? Self.epochDate
                    )
                }
                logger.warning("AppleDouble CREATE cache MISS: '\(basePath)' (keys=\(fileInfoCache.keys.sorted().joined(separator: ", ")))")

                // Look up base file
                do {
                    let (volumeID, dirID, filename) = try await resolvePath(basePath)
                    let info = try await withAFPLimit {
                        try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                    }
                    fileInfoCache[basePath] = info

                    let size = AppleDouble.calculatedSize(
                        finderInfoLength: 32,
                        resourceForkLength: Int64(info.resourceForkLength)
                    )
                    return SMBFileInfoResponse(
                        fileName: appleDoubleFilename,
                        isDirectory: false,
                        size: UInt64(size),
                        createdAt: info.creationDate ?? Self.epochDate,
                        modifiedAt: info.modificationDate ?? Self.epochDate
                    )
                } catch {
                    throw NTStatus.objectNameNotFound
                }
            }
            // TODO: Support AppleDouble writes to enable copying Classic Mac files with resource forks.
            // Would need to parse the AppleDouble data and write FinderInfo via setFileDirParams()
            // and resource fork via openFork(resourceFork: true) + write().
            throw NTStatus.accessDenied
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

        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)

        // Check if file/directory exists (use cache first)
        var fileExists = false
        var existingInfo: AFPFileInfo?

        // Check cache first to avoid AFP call
        if let cachedInfo = fileInfoCache[normalizedPath] {
            existingInfo = cachedInfo
            fileExists = true
        } else {
            do {
                existingInfo = try await withAFPLimit {
                    try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                }
                fileExists = true
                // Cache file info
                fileInfoCache[normalizedPath] = existingInfo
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
            fileInfoCache[normalizedPath] = newInfo
            enumerateCache.removeValue(forKey: dirID)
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
            fileInfoCache[normalizedPath] = newInfo
            enumerateCache.removeValue(forKey: dirID)
            return mapAFPToSMB(newInfo, path: normalizedPath)

        case .overwrite:  // FILE_OVERWRITE - must exist, truncate
            guard fileExists else {
                throw NTStatus.objectNameNotFound
            }
            // Delete and recreate to truncate
            try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
            try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
            let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            fileInfoCache[normalizedPath] = newInfo
            enumerateCache.removeValue(forKey: dirID)
            return mapAFPToSMB(newInfo, path: normalizedPath)

        case .overwriteIf:  // FILE_OVERWRITE_IF - create or truncate
            if fileExists {
                try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
            }
            try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
            let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            fileInfoCache[normalizedPath] = newInfo
            enumerateCache.removeValue(forKey: dirID)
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
            fileInfoCache[normalizedPath] = newInfo
            enumerateCache.removeValue(forKey: dirID)
            return mapAFPToSMB(newInfo, path: normalizedPath)
        }
    }

    public func close(
        path: String,
        tree: SMBTreeConnection
    ) async throws {
        // AFP doesn't have an explicit close for files opened via getFileDirParams
        // Forks are closed after each read/write operation
        // Clear cached info for this path
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        fileInfoCache.removeValue(forKey: normalizedPath)
    }

    public func read(
        path: String,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        // Handle AppleDouble reads - synthesize from AFP metadata
        if isAppleDoublePath(normalizedPath) {
            let basePath = basePathFromAppleDouble(normalizedPath)

            // Check cache first
            if let cached = appleDoubleCache[basePath],
               Date().timeIntervalSince(cached.timestamp) < appleDoubleCacheMaxAge {
                logger.info("AppleDouble cache HIT: '\(basePath)' (offset=\(offset), len=\(length), cached=\(cached.data.count))")
                let start = min(Int(offset), cached.data.count)
                let end = min(start + Int(length), cached.data.count)
                return cached.data.subdata(in: start..<end)
            }
            logger.info("AppleDouble cache MISS: '\(basePath)' (cacheKeys=\(appleDoubleCache.keys.sorted().prefix(5)))")

            // Resolve path (needed for openFork if resource fork exists)
            let (volumeID, dirID, filename) = try await resolvePath(basePath)

            // Use cached file info if available, otherwise fetch
            let info: AFPFileInfo
            if let cached = fileInfoCache[basePath] {
                info = cached
            } else {
                info = try await withAFPLimit {
                    try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                }
                fileInfoCache[basePath] = info
            }

            // Get FinderInfo
            let finderInfoData = info.finderInfo?.data
            if let fi = info.finderInfo {
                let hasCustomIcon = fi.finderFlags.contains(.hasCustomIcon)
                logger.info("AppleDouble: FinderInfo type=\(fi.fileType) creator=\(fi.creator) flags=0x\(String(fi.finderFlags.rawValue, radix: 16)) hasCustomIcon=\(hasCustomIcon)")
            }

            // Read resource fork if present
            var resourceForkData: Data? = nil
            if info.resourceForkLength > 0 {
                let forkRef = try await withAFPLimit {
                    try await client.openFork(
                        volumeID: volumeID,
                        directoryID: dirID,
                        path: filename,
                        resourceFork: true,
                        accessMode: .read
                    )
                }
                defer {
                    Task {
                        try? await client.closeFork(forkRef)
                    }
                }

                // Read entire resource fork
                var rfData = Data()
                var rfOffset: Int32 = 0
                let rfChunkSize = Int32(AFPConstants.readChunkSize)

                logger.info("AppleDouble: reading resource fork, expected length=\(info.resourceForkLength)")

                while rfOffset < Int32(info.resourceForkLength) {
                    let remaining = Int32(info.resourceForkLength) - rfOffset
                    let readSize = min(rfChunkSize, remaining)
                    let chunk = try await withAFPLimit {
                        try await client.read(
                            forkRefNum: forkRef,
                            offset: rfOffset,
                            length: readSize
                        )
                    }
                    if chunk.isEmpty {
                        logger.warning("AppleDouble: resource fork read returned empty at offset \(rfOffset)")
                        break
                    }
                    rfData.append(chunk)
                    rfOffset += Int32(chunk.count)
                    if chunk.count < readSize {
                        logger.info("AppleDouble: resource fork read returned \(chunk.count) bytes, expected \(readSize)")
                        break
                    }
                }
                logger.info("AppleDouble: resource fork read complete, got \(rfData.count) bytes")
                resourceForkData = rfData
            }

            // Build the AppleDouble file
            let appleDouble = AppleDouble.build(
                finderInfo: finderInfoData,
                resourceFork: resourceForkData
            )

            // Verify size matches what we would report in CREATE
            let expectedSize = AppleDouble.calculatedSize(
                finderInfoLength: 32,
                resourceForkLength: Int64(info.resourceForkLength)
            )
            if appleDouble.count != expectedSize {
                logger.error("AppleDouble SIZE MISMATCH: built=\(appleDouble.count), expected=\(expectedSize), rfLen=\(info.resourceForkLength), rfData=\(resourceForkData?.count ?? 0)")
            }

            // Cache the built AppleDouble
            appleDoubleCache[basePath] = (data: appleDouble, timestamp: Date())

            // Return requested range
            let start = min(Int(offset), appleDouble.count)
            let end = min(start + Int(length), appleDouble.count)
            return appleDouble.subdata(in: start..<end)
        }

        // Check file data cache first
        if let cached = fileDataCache[normalizedPath],
           Date().timeIntervalSince(cached.timestamp) < fileDataCacheMaxAge {
            logger.debug("FileData cache HIT: '\(normalizedPath)' (offset=\(offset), len=\(length), cached=\(cached.data.count))")
            let start = min(Int(offset), cached.data.count)
            let end = min(start + Int(length), cached.data.count)
            return cached.data.subdata(in: start..<end)
        }

        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)

        // Get file size to decide if we should cache it
        let fileSize: UInt64
        if let cachedInfo = fileInfoCache[normalizedPath] {
            fileSize = UInt64(cachedInfo.dataForkLength)
        } else {
            let info = try await withAFPLimit {
                try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            }
            fileInfoCache[normalizedPath] = info
            fileSize = UInt64(info.dataForkLength)
        }

        // For small files, read entire file and cache it
        if fileSize <= UInt64(fileDataCacheMaxSize) && fileSize > 0 {
            logger.debug("FileData cache MISS (caching): '\(normalizedPath)' size=\(fileSize)")

            let forkRef = try await withAFPLimit {
                try await client.openFork(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: filename,
                    resourceFork: false,
                    accessMode: .read
                )
            }

            defer {
                Task {
                    try? await client.closeFork(forkRef)
                }
            }

            // Read entire file
            var fullData = Data()
            var readOffset: Int32 = 0
            let chunkSize = Int32(AFPConstants.readChunkSize)

            while readOffset < Int32(fileSize) {
                let remaining = Int32(fileSize) - readOffset
                let readSize = min(chunkSize, remaining)
                let chunk = try await withAFPLimit {
                    try await client.read(
                        forkRefNum: forkRef,
                        offset: readOffset,
                        length: readSize
                    )
                }
                if chunk.isEmpty { break }
                fullData.append(chunk)
                readOffset += Int32(chunk.count)
                if chunk.count < readSize { break }
            }

            // Cache the file data
            fileDataCache[normalizedPath] = (data: fullData, fileSize: fileSize, timestamp: Date())

            // Return requested range
            let start = min(Int(offset), fullData.count)
            let end = min(start + Int(length), fullData.count)
            return fullData.subdata(in: start..<end)
        }

        // For large files, use cached fork reference to avoid repeated open/close
        logger.debug("FileData cache SKIP (too large): '\(normalizedPath)' size=\(fileSize)")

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
            forkRef = try await withAFPLimit {
                try await client.openFork(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: filename,
                    resourceFork: false,
                    accessMode: .read
                )
            }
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
            let chunk = try await withAFPLimit {
                try await client.read(
                    forkRefNum: forkRef,
                    offset: Int32(truncatingIfNeeded: currentOffset),
                    length: Int32(requestSize)
                )
            }

            if chunk.isEmpty {
                break  // EOF
            }

            data.append(chunk)
            currentOffset += UInt64(chunk.count)
            remaining -= UInt32(chunk.count)

            if chunk.count < requestSize {
                break  // Short read means EOF
            }
        }

        return data
    }

    public func write(
        path: String,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        // Block .DS_Store and other system files
        if isBlockedPath(normalizedPath) {
            throw NTStatus.accessDenied
        }

        // TODO: Support AppleDouble writes to enable copying Classic Mac files with resource forks.
        // Would need to parse the AppleDouble data and write FinderInfo via setFileDirParams()
        // and resource fork via openFork(resourceFork: true) + write().
        if isAppleDoublePath(normalizedPath) {
            throw NTStatus.accessDenied
        }

        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)

        // Open data fork for writing
        let forkRef = try await withAFPLimit {
            try await client.openFork(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                resourceFork: false,
                accessMode: .write
            )
        }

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

            _ = try await withAFPLimit {
                try await client.write(
                    forkRefNum: forkRef,
                    offset: Int32(truncatingIfNeeded: currentOffset),
                    data: Data(chunk)
                )
            }

            currentOffset += UInt64(writeSize)
            totalWritten += UInt32(writeSize)
            remainingData = remainingData.dropFirst(writeSize)
        }

        // Invalidate cached file info since size changed
        fileInfoCache.removeValue(forKey: normalizedPath)

        return totalWritten
    }

    public func getFileInfo(
        path: String,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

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

        // Handle AppleDouble paths - synthesize info from base file
        if isAppleDoublePath(normalizedPath) {
            let basePath = basePathFromAppleDouble(normalizedPath)
            let appleDoubleFilename = normalizedPath.split(separator: "/").last.map(String.init) ?? normalizedPath

            // Try cache first
            if let cachedInfo = fileInfoCache[basePath] {
                let size = AppleDouble.calculatedSize(
                    finderInfoLength: 32,
                    resourceForkLength: Int64(cachedInfo.resourceForkLength)
                )
                return SMBFileInfoResponse(
                    fileName: appleDoubleFilename,
                    isDirectory: false,
                    size: UInt64(size),
                    createdAt: cachedInfo.creationDate ?? Self.epochDate,
                    modifiedAt: cachedInfo.modificationDate ?? Self.epochDate
                )
            }

            // Not cached - look up base file
            do {
                let (volumeID, dirID, filename) = try await resolvePath(basePath)
                let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                fileInfoCache[basePath] = info

                let size = AppleDouble.calculatedSize(
                    finderInfoLength: 32,
                    resourceForkLength: Int64(info.resourceForkLength)
                )
                return SMBFileInfoResponse(
                    fileName: appleDoubleFilename,
                    isDirectory: false,
                    size: UInt64(size),
                    createdAt: info.creationDate ?? Self.epochDate,
                    modifiedAt: info.modificationDate ?? Self.epochDate
                )
            } catch {
                // Base file doesn't exist - AppleDouble doesn't exist either
                throw NTStatus.objectNameNotFound
            }
        }

        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)
        let info = try await withAFPLimit {
            try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        }
        fileInfoCache[normalizedPath] = info
        return mapAFPToSMB(info, path: normalizedPath)
    }

    public func queryDirectory(
        path: String,
        pattern: String,
        startIndex: Int,
        maxEntries: Int,
        tree: SMBTreeConnection
    ) async throws -> [SMBDirectoryEntry] {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        // Handle AppleDouble pattern queries without AFP calls
        // macOS Finder queries for "._*" patterns to find metadata files
        if pattern != "*" && isAppleDoublePath(pattern) {
            let basePath = basePathFromAppleDouble(pattern)
            let fullBasePath = normalizedPath.isEmpty ? basePath : "\(normalizedPath)/\(basePath)"

            // Check cache for base file
            if let cachedInfo = fileInfoCache[fullBasePath] {
                // Only synthesize AppleDouble for files with FinderInfo or resource fork
                let hasMetadata = (cachedInfo.finderInfo != nil && !cachedInfo.finderInfo!.data.allSatisfy({ $0 == 0 })) ||
                                  cachedInfo.resourceForkLength > 0

                if hasMetadata {
                    let appleDoubleSize = AppleDouble.calculatedSize(
                        finderInfoLength: 32,
                        resourceForkLength: Int64(cachedInfo.resourceForkLength)
                    )
                    return [SMBDirectoryEntry(
                        fileName: pattern,
                        fileId: UInt64(cachedInfo.nodeID) | 0x80000000,  // Mark as AppleDouble
                        isDirectory: false,
                        size: UInt64(appleDoubleSize),
                        createdAt: cachedInfo.creationDate ?? Self.epochDate,
                        modifiedAt: cachedInfo.modificationDate ?? Self.epochDate
                    )]
                }
            }
            // Base file not in cache or has no metadata - return empty (AppleDouble doesn't exist)
            return []
        }

        // Get directory ID
        let volumeID = try getDefaultVolumeID()
        var dirID: UInt32 = 2  // Root

        if !normalizedPath.isEmpty {
            let (_, parentDirID, filename) = try await resolvePath(normalizedPath)
            if filename.isEmpty {
                dirID = parentDirID
            } else {
                // Look up the directory to get its ID
                let info = try await withAFPLimit {
                    try await client.getFileDirParams(volumeID: volumeID, directoryID: parentDirID, path: filename)
                }
                guard info.isDirectory else {
                    throw NTStatus.notADirectory
                }
                dirID = info.nodeID
            }
        }

        // Enumerate directory (use cache if available)
        let entries: [AFPFileInfo]
        if let cached = enumerateCache[dirID],
           Date().timeIntervalSince(cached.timestamp) < enumerateCacheMaxAge {
            entries = cached.entries
        } else {
            entries = try await withAFPLimit {
                try await client.enumerate(volumeID: volumeID, directoryID: dirID)
            }
            enumerateCache[dirID] = (entries: entries, timestamp: Date())
        }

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
            let cleanName = sanitizeFilename(afpEntry.name)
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

            // Cache file info for later
            let entryPath = normalizedPath.isEmpty ? cleanName : "\(normalizedPath)/\(cleanName)"
            fileInfoCache[entryPath] = afpEntry
            logger.debug("Enumerate cached: '\(entryPath)'")

            // Pre-populate directory ID cache for subdirectories
            // This avoids getFileDirParams calls when navigating into these directories
            if afpEntry.isDirectory {
                let volumeName = defaultVolumeName ?? ""
                let dirCacheKey = "\(volumeName)/\(entryPath)"
                dirIDCache[dirCacheKey] = afpEntry.nodeID
            }
        }

        // Apply pagination
        let endIndex = min(startIndex + maxEntries, allEntries.count)
        if startIndex >= allEntries.count {
            return []
        }
        return Array(allEntries[startIndex..<endIndex])
    }

    public func delete(
        path: String,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)

        try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)

        // Invalidate caches
        fileInfoCache.removeValue(forKey: normalizedPath)
        enumerateCache.removeValue(forKey: dirID)  // Invalidate directory listing cache
        let volumeName = defaultVolumeName ?? ""
        let parentPath = normalizedPath.split(separator: "/").dropLast().joined(separator: "/")
        dirIDCache.removeValue(forKey: "\(volumeName)/\(parentPath)")
    }

    public func rename(
        oldPath: String,
        newPath: String,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        let normalizedFrom = oldPath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let normalizedTo = newPath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        let (volumeID, fromDirID, fromFilename) = try await resolvePath(normalizedFrom)

        // Get new name from destination path
        let toComponents = normalizedTo.split(separator: "/").map(String.init)
        let newName = toComponents.last ?? normalizedTo

        try await client.rename(
            volumeID: volumeID,
            directoryID: fromDirID,
            oldPath: fromFilename,
            newName: newName
        )

        // Invalidate caches
        fileInfoCache.removeValue(forKey: normalizedFrom)
        enumerateCache.removeValue(forKey: fromDirID)  // Invalidate directory listing cache
        let volumeName = defaultVolumeName ?? ""
        let fromParent = normalizedFrom.split(separator: "/").dropLast().joined(separator: "/")
        let toParent = normalizedTo.split(separator: "/").dropLast().joined(separator: "/")
        dirIDCache.removeValue(forKey: "\(volumeName)/\(fromParent)")
        dirIDCache.removeValue(forKey: "\(volumeName)/\(toParent)")
    }

    public func setFileInfo(
        path: String,
        info: SMBFileInfoResponse,
        tree: SMBTreeConnection
    ) async throws {
        // AFP setFileDirParams can set FinderInfo, dates, etc.
        // For now, this is a no-op as we don't have the full mapping
        logger.debug("setFileInfo not fully implemented for path: \(path)")
    }

    // MARK: - Extended Attributes (Classic Mac Metadata)

    public func getExtendedAttribute(
        path: String,
        name: String,
        tree: SMBTreeConnection
    ) async throws -> Data? {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        if normalizedPath.isEmpty {
            return nil  // Root doesn't have extended attributes
        }

        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        switch name {
        case ClassicMacAttribute.finderInfo:
            return info.finderInfo?.data
        default:
            return nil
        }
    }

    public func setExtendedAttribute(
        path: String,
        name: String,
        value: Data,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.accessDenied
        }

        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)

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
            logger.debug("Set FinderInfo for '\(normalizedPath)'")
        default:
            logger.debug("Unsupported extended attribute: \(name)")
        }
    }

    public func listExtendedAttributes(
        path: String,
        tree: SMBTreeConnection
    ) async throws -> [String] {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        if normalizedPath.isEmpty {
            return []
        }

        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)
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
        path: String,
        streamName: String,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        // Handle AFP_AfpInfo stream - synthesize 60-byte metadata
        if streamName == ClassicMacAttribute.afpInfoStream {
            return try await readAfpInfoStream(path: path, offset: offset, length: length, tree: tree)
        }

        // Only support resource fork stream
        guard streamName == ClassicMacAttribute.resourceForkStream ||
              streamName == ClassicMacAttribute.resourceForkStreamAlt else {
            throw NTStatus.objectNameNotFound
        }

        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)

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

            if chunk.isEmpty { break }

            data.append(chunk)
            currentOffset += UInt64(chunk.count)
            remaining -= UInt32(chunk.count)

            if chunk.count < requestSize { break }
        }

        return data
    }

    /// Read AFP_AfpInfo stream - synthesize 60-byte metadata from FinderInfo
    private func readAfpInfoStream(
        path: String,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        // Get file info (use cache if available)
        let info: AFPFileInfo
        if let cached = fileInfoCache[normalizedPath] {
            info = cached
        } else {
            let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)
            info = try await withAFPLimit {
                try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            }
            fileInfoCache[normalizedPath] = info
        }

        // Build AFP_AfpInfo structure (60 bytes)
        let afpInfo = buildAfpInfo(from: info)

        // Return requested range
        let start = min(Int(offset), afpInfo.count)
        let end = min(start + Int(length), afpInfo.count)
        return afpInfo.subdata(in: start..<end)
    }

    /// Build 60-byte AFP_AfpInfo structure from file info
    private nonisolated func buildAfpInfo(from info: AFPFileInfo) -> Data {
        var data = Data(capacity: 60)

        // Magic "AFP\0" (4 bytes)
        data.append(contentsOf: [0x41, 0x46, 0x50, 0x00])

        // Version 0x00010000 (4 bytes, big-endian)
        data.append(contentsOf: [0x00, 0x01, 0x00, 0x00])

        // File ID (4 bytes) - use nodeID or 0
        let fileId = UInt32(info.nodeID)
        data.append(contentsOf: withUnsafeBytes(of: fileId.bigEndian) { Array($0) })

        // Backup time (4 bytes) - 0 if not set
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        // FinderInfo (32 bytes)
        if let fi = info.finderInfo?.data, fi.count >= 32 {
            data.append(fi.prefix(32))
        } else if let fi = info.finderInfo?.data {
            data.append(fi)
            data.append(Data(count: 32 - fi.count))
        } else {
            data.append(Data(count: 32))
        }

        // ProDOS file info (2 bytes)
        data.append(contentsOf: [0x00, 0x00])

        // Reserved (10 bytes)
        data.append(Data(count: 10))

        return data
    }

    public func writeStream(
        path: String,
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
            return try await writeAfpInfoStream(path: path, offset: offset, data: data, tree: tree)
        }

        // Only support resource fork stream
        guard streamName == ClassicMacAttribute.resourceForkStream ||
              streamName == ClassicMacAttribute.resourceForkStreamAlt else {
            throw NTStatus.objectNameNotFound
        }

        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)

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

        return totalWritten
    }

    /// Write AFP_AfpInfo stream - parse 60-byte metadata and update FinderInfo
    private func writeAfpInfoStream(
        path: String,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        // AFP_AfpInfo is 60 bytes; we need at least the FinderInfo portion (offset 16, 32 bytes)
        // For partial writes, we need to handle the offset
        guard data.count > 0 else {
            return 0
        }

        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        // Read existing AFP_AfpInfo if doing partial write
        var fullData: Data
        if offset > 0 || data.count < 60 {
            // Get existing info to merge
            let info: AFPFileInfo
            if let cached = fileInfoCache[normalizedPath] {
                info = cached
            } else {
                let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)
                info = try await withAFPLimit {
                    try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                }
            }
            fullData = buildAfpInfo(from: info)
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
        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)
        try await client.setFileDirParams(
            volumeID: volumeID,
            directoryID: dirID,
            path: filename,
            finderInfo: finderInfo
        )

        // Invalidate cached file info since FinderInfo changed
        fileInfoCache.removeValue(forKey: normalizedPath)

        logger.debug("Updated FinderInfo for '\(normalizedPath)' via AFP_AfpInfo stream")
        return UInt32(data.count)
    }

    public func getStreamInfo(
        path: String,
        tree: SMBTreeConnection
    ) async throws -> [(name: String, size: UInt64)] {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        if normalizedPath.isEmpty {
            return []  // Root doesn't have streams
        }

        // Check cache first
        if let cachedInfo = fileInfoCache[normalizedPath] {
            return buildStreamInfo(from: cachedInfo)
        }

        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        fileInfoCache[normalizedPath] = info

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

    /// Check if path is an AppleDouble sidecar file (._*)
    private nonisolated func isAppleDoublePath(_ path: String) -> Bool {
        let filename = path.split(separator: "/").last.map(String.init) ?? path
        return filename.hasPrefix("._")
    }

    /// Get the base filename from an AppleDouble path
    /// e.g., "folder/._file.txt" -> "folder/file.txt"
    private nonisolated func basePathFromAppleDouble(_ path: String) -> String {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let lastComponent = components.last, lastComponent.hasPrefix("._") else {
            return path
        }
        let baseName = String(lastComponent.dropFirst(2))  // Remove "._" prefix
        if components.count == 1 {
            return baseName
        }
        return components.dropLast().joined(separator: "/") + "/" + baseName
    }

    /// Get the AppleDouble filename from a base filename
    /// e.g., "file.txt" -> "._file.txt"
    private nonisolated func appleDoubleFilename(for filename: String) -> String {
        return "._" + filename
    }

    private nonisolated func mapAFPToSMB(_ info: AFPFileInfo, path: String) -> SMBFileInfoResponse {
        return SMBFileInfoResponse(
            fileName: sanitizeFilename(info.name),
            isDirectory: info.isDirectory,
            size: UInt64(info.dataForkLength),
            createdAt: info.creationDate ?? Self.epochDate,
            modifiedAt: info.modificationDate ?? Self.epochDate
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

    /// Simple pattern matching for directory queries
    private nonisolated func matchesPattern(_ name: String, pattern: String) -> Bool {
        // Handle common patterns
        if pattern == "*" { return true }
        if pattern == "*.*" { return name.contains(".") }

        // Simple prefix/suffix matching
        if pattern.hasPrefix("*") && pattern.hasSuffix("*") {
            let middle = String(pattern.dropFirst().dropLast())
            return name.lowercased().contains(middle.lowercased())
        }
        if pattern.hasPrefix("*") {
            let suffix = String(pattern.dropFirst())
            return name.lowercased().hasSuffix(suffix.lowercased())
        }
        if pattern.hasSuffix("*") {
            let prefix = String(pattern.dropLast())
            return name.lowercased().hasPrefix(prefix.lowercased())
        }

        return name.lowercased() == pattern.lowercased()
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
