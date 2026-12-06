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
    private let logger = Logger(label: "com.codebutler.aftertalk.smb.afp")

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
    // Key format: "<volumeID>:\0<component1>\0<component2>"
    private var dirIDCache: [String: (dirID: UInt32, timestamp: Date)] = [:]
    private let dirIDCacheTTL: TimeInterval = 60  // 60 seconds
    private let dirIDCacheMaxEntries: Int = 2048

    // Default volume name (first volume opened)
    private var defaultVolumeName: String?
    private var defaultVolumeID: UInt16?

    // Buffer for AppleDouble writes - bounded to prevent OOM
    // Key: "<volumeID>:<path>", Value: accumulated data
    private var appleDoubleWriteBuffer: [String: Data] = [:]
    private let maxAppleDoubleBufferBytes: Int = 16 * 1024 * 1024
    private let maxAppleDoubleBufferedFiles: Int = 64

    // Cache open AFP fork references to avoid repeated open/close cycles
    // Key: "<volumeID>:<path>", Value: (forkRef, volumeID, dirID, filename, timestamp)
    private var openForkCache: [String: (forkRef: UInt16, volumeID: UInt16, dirID: UInt32, filename: String, timestamp: Date)] = [:]
    private let openForkCacheMaxCount: Int = 10  // Max open forks to cache
    private let openForkCacheMaxAge: TimeInterval = 60  // Close forks after 1 minute idle

    public var isReadOnly: Bool {
        readOnly
    }

    public init(client: AFPClient, readOnly: Bool = false) {
        self.client = client
        self.readOnly = readOnly
        self.appleDoubleHelper = AppleDoubleHelper(
            client: client,
            cacheTTL: 60,
            logger: Logger(label: "com.codebutler.aftertalk.smb.appledouble")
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
            openVolumes[firstVolume.name.lowercased()] = volumeID
            defaultVolumeName = firstVolume.name
            defaultVolumeID = volumeID
            logger.info("Opened default volume '\(firstVolume.name)' (ID: \(volumeID))")
        }

        isConnected = true
        logger.info("Connected to AFP server\(readOnly ? " [read-only]" : "")")
    }

    /// Close all cached open forks and clear pending buffers (called on shutdown)
    public func closeAllResources() async {
        let forks = Array(openForkCache.values)
        openForkCache.removeAll()
        appleDoubleWriteBuffer.removeAll()
        dirIDCache.removeAll()
        directoryCache.clear()
        for fork in forks {
            try? await client.closeFork(fork.forkRef)
        }
    }

    /// Check if connected
    public var connected: Bool {
        isConnected
    }

    /// Resolve and lazily open the AFP volume corresponding to `tree.shareName`
    private func resolveVolume(for tree: SMBTreeConnection) async throws -> (volumeID: UInt16, volumeName: String) {
        let shareKey = tree.shareName.lowercased()
        if let existing = openVolumes[shareKey] {
            return (existing, tree.shareName)
        }
        // Attempt to open the requested AFP volume on demand
        if !tree.shareName.isEmpty && shareKey != "ipc$" {
            do {
                let volumes = try await client.getVolumes()
                if let match = volumes.first(where: { $0.name.caseInsensitiveCompare(tree.shareName) == .orderedSame }) {
                    let volumeID = try await client.openVolume(name: match.name)
                    openVolumes[shareKey] = volumeID
                    logger.info("Opened AFP volume '\(match.name)' for share '\(tree.shareName)' (ID: \(volumeID))")
                    return (volumeID, match.name)
                }
            } catch let error as AFPError {
                throw AFPToSMBErrorMapper.map(error)
            }
            throw NTStatus.badNetworkName
        }
        guard let volumeID = defaultVolumeID, let volumeName = defaultVolumeName else {
            throw NTStatus.badNetworkName
        }
        return (volumeID, volumeName)
    }

    private func forkCacheKey(volumeID: UInt16, path: SMBPath) -> String {
        "\(volumeID):\(path.components.joined(separator: "\0"))"
    }

    private func dirCacheKey(volumeID: UInt16, components: [String]) -> String {
        "\(volumeID):\0\(components.joined(separator: "\0"))"
    }

    private func cacheDirectoryID(volumeID: UInt16, components: [String], dirID: UInt32) {
        let now = Date()
        if dirIDCache.count >= dirIDCacheMaxEntries {
            dirIDCache = dirIDCache.filter { now.timeIntervalSince($0.value.timestamp) <= dirIDCacheTTL }
            if dirIDCache.count >= dirIDCacheMaxEntries {
                let overflow = dirIDCache.count - dirIDCacheMaxEntries + 1
                let oldest = dirIDCache.sorted { $0.value.timestamp < $1.value.timestamp }.prefix(overflow).map(\.key)
                for key in oldest { dirIDCache.removeValue(forKey: key) }
            }
        }
        dirIDCache[dirCacheKey(volumeID: volumeID, components: components)] = (dirID: dirID, timestamp: now)
    }

    private nonisolated func validateAFP32BitRange(offset: UInt64, length: UInt64 = 0) throws -> (offset: Int32, length: Int32) {
        guard offset <= UInt64(Int32.max),
              length <= UInt64(Int32.max),
              offset + length <= UInt64(Int32.max) else {
            throw NTStatus.invalidParameter
        }
        return (Int32(offset), Int32(length))
    }

    /// Resolve a multi-component path to (volumeID, directoryID, filename) within the tree's share volume
    private func resolvePath(_ path: SMBPath, tree: SMBTreeConnection) async throws -> (volumeID: UInt16, directoryID: UInt32, filename: String) {
        try path.validate()
        let (volumeID, _) = try await resolveVolume(for: tree)

        let components = path.components
        if components.isEmpty {
            return (volumeID, 2, "")  // Root directory
        }

        if components.count == 1 {
            return (volumeID, 2, components[0])
        }

        let parentComponents = Array(components.dropLast())
        let fullParentKey = dirCacheKey(volumeID: volumeID, components: parentComponents)

        if let cached = dirIDCache[fullParentKey] {
            if Date().timeIntervalSince(cached.timestamp) > dirIDCacheTTL {
                dirIDCache.removeValue(forKey: fullParentKey)
            } else {
                return (volumeID, cached.dirID, components.last!)
            }
        }

        var currentDirID: UInt32 = 2
        var prefixComponents: [String] = []

        for component in parentComponents {
            prefixComponents.append(component)
            let intermediateKey = dirCacheKey(volumeID: volumeID, components: prefixComponents)

            if let cached = dirIDCache[intermediateKey] {
                if Date().timeIntervalSince(cached.timestamp) > dirIDCacheTTL {
                    dirIDCache.removeValue(forKey: intermediateKey)
                } else {
                    currentDirID = cached.dirID
                    continue
                }
            }

            let info: AFPFileInfo
            do {
                info = try await client.getFileDirParams(volumeID: volumeID, directoryID: currentDirID, path: component)
            } catch let error as AFPError {
                throw AFPToSMBErrorMapper.map(error)
            }
            guard info.isDirectory else {
                throw NTStatus.objectPathNotFound
            }
            currentDirID = info.nodeID
            cacheDirectoryID(volumeID: volumeID, components: prefixComponents, dirID: currentDirID)
        }

        return (volumeID, currentDirID, components.last!)
    }

    /// Run a body with an open AFP fork and ALWAYS await flush/close before returning or rethrowing
    private func withOpenFork<T>(
        volumeID: UInt16,
        directoryID: UInt32,
        filename: String,
        resourceFork: Bool,
        accessMode: ForkAccessMode,
        flushOnClose: Bool,
        body: (UInt16) async throws -> T
    ) async throws -> T {
        let forkRef: UInt16
        do {
            forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: directoryID,
                path: filename,
                resourceFork: resourceFork,
                accessMode: accessMode
            )
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }

        do {
            let result = try await body(forkRef)
            if flushOnClose {
                try? await client.flushFork(forkRef)
            }
            try? await client.closeFork(forkRef)
            return result
        } catch {
            if flushOnClose {
                try? await client.flushFork(forkRef)
            }
            try? await client.closeFork(forkRef)
            if let afpError = error as? AFPError {
                throw AFPToSMBErrorMapper.map(afpError)
            }
            throw error
        }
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
        try smbPath.validate()
        let normalizedPath = smbPath.cacheKey

        // Block .DS_Store and other system files
        if isBlockedPath(smbPath) {
            throw NTStatus.accessDenied
        }

        // Enforce read-only mode on mutating dispositions
        if readOnly && disposition != .open {
            throw NTStatus.mediaWriteProtected
        }

        // Handle AppleDouble paths - preserve Classic Mac '/' in filenames using SMBPath directly
        if let baseSmbPath = smbPath.appleDoubleBasePath {
            let appleDoubleFilename = smbPath.filename

            var baseFileExists = false
            var baseFileInfo: AFPFileInfo?
            var resolvedBase: (volumeID: UInt16, directoryID: UInt32, filename: String)?
            do {
                let res = try await resolvePath(baseSmbPath, tree: tree)
                resolvedBase = res
                baseFileInfo = try await client.getFileDirParams(volumeID: res.volumeID, directoryID: res.directoryID, path: res.filename)
                baseFileExists = true
            } catch {
                baseFileExists = false
            }

            switch disposition {
            case .open:
                guard baseFileExists, let res = resolvedBase else {
                    throw NTStatus.objectNameNotFound
                }
                do {
                    guard let fileInfo = try await appleDoubleHelper.getAppleDoubleFileInfo(
                        volumeID: res.volumeID,
                        directoryID: res.directoryID,
                        filename: res.filename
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
                } catch let error as AFPError {
                    throw AFPToSMBErrorMapper.map(error)
                } catch {
                    throw NTStatus.objectNameNotFound
                }

            case .create, .openIf, .overwrite, .overwriteIf, .supersede:
                guard baseFileExists, let info = baseFileInfo, let res = resolvedBase else {
                    throw NTStatus.objectNameNotFound
                }

                let bufKey = forkCacheKey(volumeID: res.volumeID, path: smbPath)
                appleDoubleWriteBuffer.removeValue(forKey: bufKey)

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
        if smbPath.isRoot {
            _ = try await resolveVolume(for: tree)
            return SMBFileInfoResponse(
                fileName: "",
                isDirectory: true,
                size: 0,
                createdAt: rootTimestamp,
                modifiedAt: rootTimestamp
            )
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)

        var fileExists = false
        var existingInfo: AFPFileInfo?

        do {
            existingInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            fileExists = true
        } catch let error as AFPError {
            if case .afpError(let code, _) = error,
               code == AFPResultCode.objectNotFound.rawValue || code == AFPResultCode.itemNotFound.rawValue {
                fileExists = false
            } else {
                throw AFPToSMBErrorMapper.map(error)
            }
        }

        do {
            switch disposition {
            case .open:
                guard fileExists, let info = existingInfo else {
                    throw NTStatus.objectNameNotFound
                }
                return mapAFPToSMB(info, path: normalizedPath)

            case .create:
                guard !fileExists else {
                    throw NTStatus.objectNameCollision
                }
                if isDirectory {
                    _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
                } else {
                    try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
                }
                directoryCache.invalidateDirectory(dirPath: smbPath.parent.cacheKey)
                let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                return mapAFPToSMB(newInfo, path: normalizedPath)

            case .openIf:
                if fileExists, let info = existingInfo {
                    return mapAFPToSMB(info, path: normalizedPath)
                }
                if isDirectory {
                    _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
                } else {
                    try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
                }
                directoryCache.invalidateDirectory(dirPath: smbPath.parent.cacheKey)
                let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                return mapAFPToSMB(newInfo, path: normalizedPath)

            case .overwrite:
                guard fileExists else {
                    throw NTStatus.objectNameNotFound
                }
                if let fork = openForkCache.removeValue(forKey: forkCacheKey(volumeID: volumeID, path: smbPath)) {
                    try? await client.closeFork(fork.forkRef)
                }
                try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
                try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
                directoryCache.invalidate(path: normalizedPath)
                let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                return mapAFPToSMB(newInfo, path: normalizedPath)

            case .overwriteIf:
                if fileExists {
                    if let fork = openForkCache.removeValue(forKey: forkCacheKey(volumeID: volumeID, path: smbPath)) {
                        try? await client.closeFork(fork.forkRef)
                    }
                    try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
                }
                try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
                directoryCache.invalidateDirectory(dirPath: smbPath.parent.cacheKey)
                let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                return mapAFPToSMB(newInfo, path: normalizedPath)

            case .supersede:
                if fileExists {
                    if let fork = openForkCache.removeValue(forKey: forkCacheKey(volumeID: volumeID, path: smbPath)) {
                        try? await client.closeFork(fork.forkRef)
                    }
                    try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
                }
                if isDirectory {
                    _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
                } else {
                    try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
                }
                directoryCache.invalidateDirectory(dirPath: smbPath.parent.cacheKey)
                let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                return mapAFPToSMB(newInfo, path: normalizedPath)
            }
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }
    }

    public func close(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        guard let (volumeID, _) = try? await resolveVolume(for: tree) else {
            return
        }
        let cacheKey = forkCacheKey(volumeID: volumeID, path: smbPath)

        // Flush any pending AppleDouble writes
        if smbPath.isAppleDouble {
            if let buffer = appleDoubleWriteBuffer.removeValue(forKey: cacheKey) {
                if let parsed = AppleDouble.parse(buffer) {
                    try await commitAppleDouble(
                        smbPath: smbPath,
                        tree: tree,
                        parsed: parsed
                    )
                    logger.debug("Flushed AppleDouble write buffer on close for '\(smbPath.description)'")
                }
            }
        }

        // Close any cached read fork for this file
        if let fork = openForkCache.removeValue(forKey: cacheKey) {
            try? await client.closeFork(fork.forkRef)
        }
    }

    public func read(
        path smbPath: SMBPath,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        try smbPath.validate()

        // Handle AppleDouble reads - synthesize from AFP metadata via helper
        if let baseSmbPath = smbPath.appleDoubleBasePath {
            let (volumeID, dirID, filename) = try await resolvePath(baseSmbPath, tree: tree)

            let appleDouble: Data?
            do {
                appleDouble = try await appleDoubleHelper.readAppleDouble(
                    volumeID: volumeID,
                    directoryID: dirID,
                    filename: filename
                )
            } catch let error as AFPError {
                throw AFPToSMBErrorMapper.map(error)
            }

            guard let data = appleDouble else {
                throw NTStatus.objectNameNotFound
            }

            guard offset < UInt64(data.count) else {
                return Data()
            }
            let start = Int(offset)
            let readLen = min(Int(clamping: length), data.count - start)
            return data.subdata(in: start..<(start + readLen))
        }

        let (afpOffset, afpLength) = try validateAFP32BitRange(offset: offset, length: UInt64(length))
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)
        let cacheKey = forkCacheKey(volumeID: volumeID, path: smbPath)

        // Use cached fork reference to avoid repeated open/close cycles
        let forkRef: UInt16
        if let cached = openForkCache[cacheKey],
           Date().timeIntervalSince(cached.timestamp) < openForkCacheMaxAge {
            forkRef = cached.forkRef
            var updated = cached
            updated.timestamp = Date()
            openForkCache[cacheKey] = updated
        } else {
            // Remove before awaiting close to avoid reentrancy double-close races
            if let expired = openForkCache.removeValue(forKey: cacheKey) {
                try? await client.closeFork(expired.forkRef)
            }

            if openForkCache.count >= openForkCacheMaxCount {
                if let oldestKey = openForkCache.min(by: { $0.value.timestamp < $1.value.timestamp })?.key,
                   let oldest = openForkCache.removeValue(forKey: oldestKey) {
                    try? await client.closeFork(oldest.forkRef)
                }
            }

            do {
                forkRef = try await client.openFork(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: filename,
                    resourceFork: false,
                    accessMode: .read
                )
            } catch let error as AFPError {
                throw AFPToSMBErrorMapper.map(error)
            }

            // Re-check if a concurrent task already cached a fork while we awaited openFork
            if let raced = openForkCache.removeValue(forKey: cacheKey) {
                try? await client.closeFork(raced.forkRef)
            }
            openForkCache[cacheKey] = (forkRef: forkRef, volumeID: volumeID, dirID: dirID, filename: filename, timestamp: Date())
        }

        do {
            return try await client.read(
                forkRefNum: forkRef,
                offset: afpOffset,
                length: afpLength
            )
        } catch let error as AFPError {
            // Evict potentially stale fork on error
            if let stale = openForkCache.removeValue(forKey: cacheKey) {
                try? await client.closeFork(stale.forkRef)
            }
            throw AFPToSMBErrorMapper.map(error)
        }
    }

    public func write(
        path smbPath: SMBPath,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        guard !readOnly else {
            throw NTStatus.mediaWriteProtected
        }
        try smbPath.validate()

        let normalizedPath = smbPath.cacheKey

        // Block .DS_Store and other system files
        if isBlockedPath(smbPath) {
            throw NTStatus.accessDenied
        }

        // Handle AppleDouble writes - buffer data and write to base file's metadata/resource fork
        if smbPath.isAppleDouble {
            return try await writeAppleDouble(
                path: smbPath,
                offset: offset,
                data: data,
                tree: tree
            )
        }

        _ = try validateAFP32BitRange(offset: offset, length: UInt64(data.count))
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)
        let cacheKey = forkCacheKey(volumeID: volumeID, path: smbPath)

        // Close any cached read fork before opening for write
        if let cached = openForkCache.removeValue(forKey: cacheKey) {
            try? await client.closeFork(cached.forkRef)
        }

        let totalWritten = try await withOpenFork(
            volumeID: volumeID,
            directoryID: dirID,
            filename: filename,
            resourceFork: false,
            accessMode: .write,
            flushOnClose: true
        ) { forkRef in
            var currentOffset = offset
            let chunkSize = AFPConstants.writeChunkSize
            var written: UInt32 = 0
            var remainingData = data

            while !remainingData.isEmpty {
                let writeSize = min(chunkSize, remainingData.count)
                let chunk = remainingData.prefix(writeSize)
                let (chunkOffset, _) = try validateAFP32BitRange(offset: currentOffset, length: UInt64(writeSize))

                _ = try await client.write(
                    forkRefNum: forkRef,
                    offset: chunkOffset,
                    data: Data(chunk)
                )

                currentOffset += UInt64(writeSize)
                written += UInt32(writeSize)
                remainingData = remainingData.dropFirst(writeSize)
            }
            return written
        }

        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: normalizedPath)

        return totalWritten
    }

    /// Write AppleDouble data to base file's FinderInfo and resource fork (bounded buffer)
    private func writeAppleDouble(
        path smbPath: SMBPath,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        let (volumeID, _) = try await resolveVolume(for: tree)
        let bufKey = forkCacheKey(volumeID: volumeID, path: smbPath)

        guard let startOffset = Int(exactly: offset),
              startOffset >= 0,
              data.count <= maxAppleDoubleBufferBytes - startOffset else {
            throw NTStatus.diskFull
        }

        if appleDoubleWriteBuffer[bufKey] == nil && appleDoubleWriteBuffer.count >= maxAppleDoubleBufferedFiles {
            throw NTStatus.quotaExceeded
        }

        var buffer = appleDoubleWriteBuffer[bufKey] ?? Data()
        let requiredSize = startOffset + data.count
        if buffer.count < requiredSize {
            buffer.append(Data(count: requiredSize - buffer.count))
        }

        let startIndex = buffer.startIndex + startOffset
        buffer.replaceSubrange(startIndex..<(startIndex + data.count), with: data)
        appleDoubleWriteBuffer[bufKey] = buffer

        if buffer.count >= 26, let parsed = AppleDouble.parse(buffer) {
            try await commitAppleDouble(
                smbPath: smbPath,
                tree: tree,
                parsed: parsed
            )
        }

        return UInt32(data.count)
    }

    /// Commit parsed AppleDouble data to the base file's AFP metadata and resource fork
    private func commitAppleDouble(
        smbPath: SMBPath,
        tree: SMBTreeConnection,
        parsed: AppleDouble.ParsedData
    ) async throws {
        guard let baseSmbPath = smbPath.appleDoubleBasePath else {
            throw NTStatus.objectNameInvalid
        }
        let (volumeID, dirID, filename) = try await resolvePath(baseSmbPath, tree: tree)

        do {
            if let finderInfoData = parsed.finderInfo, finderInfoData.count >= 32 {
                let finderInfo = FinderInfo(data: finderInfoData.prefix(32))
                try await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: filename,
                    finderInfo: finderInfo
                )
            }
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }

        if let resourceFork = parsed.resourceFork, !resourceFork.isEmpty {
            _ = try validateAFP32BitRange(offset: 0, length: UInt64(resourceFork.count))
            try await withOpenFork(
                volumeID: volumeID,
                directoryID: dirID,
                filename: filename,
                resourceFork: true,
                accessMode: .write,
                flushOnClose: true
            ) { forkRef in
                try await client.setForkParams(forkRef, length: 0)
                var currentOffset: UInt64 = 0
                let chunkSize = AFPConstants.writeChunkSize
                var remainingData = resourceFork

                while !remainingData.isEmpty {
                    let writeSize = min(chunkSize, remainingData.count)
                    let chunk = remainingData.prefix(writeSize)
                    let (chunkOffset, _) = try validateAFP32BitRange(offset: currentOffset, length: UInt64(writeSize))

                    _ = try await client.write(
                        forkRefNum: forkRef,
                        offset: chunkOffset,
                        data: Data(chunk)
                    )

                    currentOffset += UInt64(writeSize)
                    remainingData = remainingData.dropFirst(writeSize)
                }
            }
        }

        await appleDoubleHelper.invalidateCache(path: baseSmbPath.cacheKey)
        directoryCache.invalidate(path: baseSmbPath.cacheKey)
    }

    public func getFileInfo(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        try smbPath.validate()
        let normalizedPath = smbPath.cacheKey

        if smbPath.isRoot {
            _ = try await resolveVolume(for: tree)
            return SMBFileInfoResponse(
                fileName: "",
                isDirectory: true,
                size: 0,
                createdAt: rootTimestamp,
                modifiedAt: rootTimestamp
            )
        }

        if let baseSmbPath = smbPath.appleDoubleBasePath {
            let appleDoubleFilename = smbPath.filename
            do {
                let (volumeID, dirID, filename) = try await resolvePath(baseSmbPath, tree: tree)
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
            } catch let error as AFPError {
                throw AFPToSMBErrorMapper.map(error)
            } catch {
                throw NTStatus.objectNameNotFound
            }
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)
        do {
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            return mapAFPToSMB(info, path: normalizedPath)
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }
    }

    public func queryDirectory(
        path smbPath: SMBPath,
        pattern: String,
        startIndex: Int,
        maxEntries: Int,
        tree: SMBTreeConnection
    ) async throws -> [SMBDirectoryEntry] {
        try smbPath.validate()
        guard startIndex >= 0, maxEntries > 0 else { return [] }

        let normalizedPath = smbPath.cacheKey

        // Handle AppleDouble pattern queries (only on startIndex == 0 to avoid infinite enumeration loops!)
        if pattern != "*" && ClassicMacPath.isAppleDouble(pattern) {
            guard startIndex == 0 else { return [] }
            let baseFilename = String(pattern.dropFirst(2))
            guard !baseFilename.isEmpty && baseFilename != "." && baseFilename != ".." else { return [] }
            let baseSmbPath = smbPath.appending(baseFilename)

            do {
                let (volumeID, dirID, filename) = try await resolvePath(baseSmbPath, tree: tree)
                if let fileInfo = try await appleDoubleHelper.getAppleDoubleFileInfo(
                    volumeID: volumeID,
                    directoryID: dirID,
                    filename: filename
                ) {
                    return [SMBDirectoryEntry(
                        fileName: pattern,
                        fileId: UInt64(fileInfo.nodeID) | 0x80000000,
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

        let (volumeID, _) = try await resolveVolume(for: tree)
        var dirID: UInt32 = 2

        if !smbPath.isRoot {
            let (_, parentDirID, filename) = try await resolvePath(smbPath, tree: tree)
            if filename.isEmpty {
                dirID = parentDirID
            } else {
                let info: AFPFileInfo
                do {
                    info = try await client.getFileDirParams(volumeID: volumeID, directoryID: parentDirID, path: filename)
                } catch let error as AFPError {
                    throw AFPToSMBErrorMapper.map(error)
                }
                guard info.isDirectory else {
                    throw NTStatus.notADirectory
                }
                dirID = info.nodeID
            }
        }

        // Optimization: specific filename (no wildcards). MUST guard startIndex == 0!
        let isSpecificFile = !pattern.isEmpty && pattern != "*" && !pattern.contains("*") && !pattern.contains("?")

        if isSpecificFile && pattern != "." && pattern != ".." {
            guard startIndex == 0 else { return [] }
            let dirCacheNamespace = "\(volumeID):\(normalizedPath)"

            if let cached = directoryCache.getWithMtime(dirPath: dirCacheNamespace, fileName: pattern) {
                if !cached.isExpired {
                    return [cached.entry]
                }

                do {
                    let afpEntry = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: pattern)
                    let currentMtime = afpEntry.modificationDate ?? Self.epochDate

                    if currentMtime == cached.mtime {
                        directoryCache.refreshTTL(dirPath: dirCacheNamespace, fileName: pattern)
                        return [cached.entry]
                    }

                    let entry = buildSMBDirectoryEntry(from: afpEntry, pattern: pattern)
                    directoryCache.update(dirPath: dirCacheNamespace, fileName: pattern, entry: entry)

                    if afpEntry.isDirectory {
                        let cleanName = ClassicMacPath.sanitizeFilename(afpEntry.name)
                        let childName = cleanName.isEmpty ? pattern : cleanName
                        cacheDirectoryID(volumeID: volumeID, components: smbPath.components + [childName], dirID: afpEntry.nodeID)
                    }
                    return [entry]
                } catch {
                    directoryCache.invalidate(path: directoryCache.makeKey(dirPath: dirCacheNamespace, fileName: pattern))
                    return []
                }
            }

            do {
                let afpEntry = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: pattern)
                let entry = buildSMBDirectoryEntry(from: afpEntry, pattern: pattern)
                directoryCache.update(dirPath: dirCacheNamespace, fileName: pattern, entry: entry)

                if afpEntry.isDirectory {
                    let cleanName = ClassicMacPath.sanitizeFilename(afpEntry.name)
                    let childName = cleanName.isEmpty ? pattern : cleanName
                    cacheDirectoryID(volumeID: volumeID, components: smbPath.components + [childName], dirID: afpEntry.nodeID)
                }
                return [entry]
            } catch {
                return []
            }
        }

        let entries: [AFPFileInfo]
        do {
            entries = try await client.enumerate(volumeID: volumeID, directoryID: dirID)
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }

        var allEntries: [SMBDirectoryEntry] = []

        if pattern == "*" || SMBPatternMatcher.matches(".", pattern: pattern) {
            allEntries.append(SMBDirectoryEntry(
                fileName: ".",
                fileId: UInt64(dirID),
                isDirectory: true,
                size: 0,
                createdAt: rootTimestamp,
                modifiedAt: rootTimestamp
            ))
        }
        if pattern == "*" || SMBPatternMatcher.matches("..", pattern: pattern) {
            allEntries.append(SMBDirectoryEntry(
                fileName: "..",
                fileId: 0,
                isDirectory: true,
                size: 0,
                createdAt: rootTimestamp,
                modifiedAt: rootTimestamp
            ))
        }

        for afpEntry in entries {
            let cleanName = ClassicMacPath.sanitizeFilename(afpEntry.name)
            if cleanName.isEmpty { continue }

            if pattern != "*" && !SMBPatternMatcher.matches(cleanName, pattern: pattern) {
                continue
            }

            let finderInfoData = afpEntry.finderInfo?.data ?? Data(count: 16)
            let resourceForkSize = UInt64(afpEntry.resourceForkLength)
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

            if afpEntry.isDirectory {
                cacheDirectoryID(volumeID: volumeID, components: smbPath.components + [cleanName], dirID: afpEntry.nodeID)
            }
        }

        if pattern == "*" {
            directoryCache.populate(dirPath: "\(volumeID):\(normalizedPath)", entries: allEntries)
        }

        if startIndex >= allEntries.count {
            return []
        }
        let endIndex = min(startIndex + maxEntries, allEntries.count)
        return Array(allEntries[startIndex..<endIndex])
    }

    public func delete(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.mediaWriteProtected
        }
        try smbPath.validate()
        guard !smbPath.isRoot else {
            throw NTStatus.accessDenied
        }

        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)
        let cacheKey = forkCacheKey(volumeID: volumeID, path: smbPath)

        if let fork = openForkCache.removeValue(forKey: cacheKey) {
            try? await client.closeFork(fork.forkRef)
        }

        do {
            try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }

        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: "\(volumeID):\(normalizedPath)")
        dirIDCache.removeValue(forKey: dirCacheKey(volumeID: volumeID, components: smbPath.components))
    }

    public func rename(
        oldPath fromPath: SMBPath,
        newPath toPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.mediaWriteProtected
        }
        try fromPath.validate()
        try toPath.validate()
        guard !fromPath.isRoot && !toPath.isRoot else {
            throw NTStatus.invalidParameter
        }

        let (volumeID, fromDirID, fromFilename) = try await resolvePath(fromPath, tree: tree)
        let (toVolumeID, toDirID, toFilename) = try await resolvePath(toPath, tree: tree)
        guard volumeID == toVolumeID else {
            throw NTStatus.notSameDevice
        }

        let cacheKey = forkCacheKey(volumeID: volumeID, path: fromPath)
        if let fork = openForkCache.removeValue(forKey: cacheKey) {
            try? await client.closeFork(fork.forkRef)
        }

        do {
            if fromDirID == toDirID {
                try await client.rename(
                    volumeID: volumeID,
                    directoryID: fromDirID,
                    oldPath: fromFilename,
                    newName: toFilename
                )
            } else {
                try await client.moveAndRename(
                    volumeID: volumeID,
                    sourceDirectoryID: fromDirID,
                    destDirectoryID: toDirID,
                    sourcePath: fromFilename,
                    destPath: "",
                    newName: toFilename
                )
            }
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }

        await appleDoubleHelper.invalidateCache(path: fromPath.cacheKey)
        await appleDoubleHelper.invalidateCache(path: toPath.cacheKey)
        directoryCache.invalidateDirectory(dirPath: "\(volumeID):\(fromPath.parent.cacheKey)")
        directoryCache.invalidateDirectory(dirPath: "\(volumeID):\(toPath.parent.cacheKey)")
        dirIDCache.removeValue(forKey: dirCacheKey(volumeID: volumeID, components: fromPath.components))
    }

    public func setFileInfo(
        path smbPath: SMBPath,
        info: SMBFileInfoResponse,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.mediaWriteProtected
        }
        logger.debug("setFileInfo not fully implemented for path: \(smbPath.cacheKey)")
    }

    public func setFileTimestamps(
        path smbPath: SMBPath,
        creationTime: Date?,
        modificationTime: Date?,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.mediaWriteProtected
        }
        try smbPath.validate()

        if smbPath.isRoot {
            return
        }
        guard creationTime != nil || modificationTime != nil else {
            return
        }

        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)

        do {
            try await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                creationDate: creationTime,
                modificationDate: modificationTime
            )
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }

        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: "\(volumeID):\(normalizedPath)")
    }

    public func truncateFile(
        path smbPath: SMBPath,
        newSize: UInt64,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.mediaWriteProtected
        }
        try smbPath.validate()
        let (validatedSize, _) = try validateAFP32BitRange(offset: newSize)

        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)
        let cacheKey = forkCacheKey(volumeID: volumeID, path: smbPath)

        if let fork = openForkCache.removeValue(forKey: cacheKey) {
            try? await client.closeFork(fork.forkRef)
        }

        try await withOpenFork(
            volumeID: volumeID,
            directoryID: dirID,
            filename: filename,
            resourceFork: false,
            accessMode: .write,
            flushOnClose: true
        ) { forkRef in
            try await client.setForkParams(forkRef, length: Int64(validatedSize))
        }

        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: "\(volumeID):\(normalizedPath)")
    }

    public func truncateStream(
        path smbPath: SMBPath,
        streamName: String,
        newSize: UInt64,
        tree: SMBTreeConnection
    ) async throws {
        guard !readOnly else {
            throw NTStatus.mediaWriteProtected
        }
        try smbPath.validate()

        if streamName == ClassicMacAttribute.afpInfoStream {
            // AFP_AfpInfo is fixed 60 bytes; accept no-op truncates for Finder compatibility
            return
        }

        guard streamName == ClassicMacAttribute.resourceForkStream ||
              streamName == ClassicMacAttribute.resourceForkStreamAlt else {
            throw NTStatus.objectNameNotFound
        }

        let (validatedSize, _) = try validateAFP32BitRange(offset: newSize)
        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)

        try await withOpenFork(
            volumeID: volumeID,
            directoryID: dirID,
            filename: filename,
            resourceFork: true,
            accessMode: .write,
            flushOnClose: true
        ) { forkRef in
            try await client.setForkParams(forkRef, length: Int64(validatedSize))
        }

        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: "\(volumeID):\(normalizedPath)")
    }

    // MARK: - Extended Attributes (Classic Mac Metadata)

    public func getExtendedAttribute(
        path smbPath: SMBPath,
        name: String,
        tree: SMBTreeConnection
    ) async throws -> Data? {
        try smbPath.validate()
        if smbPath.isRoot {
            return nil
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)
        let info: AFPFileInfo
        do {
            info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }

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
            throw NTStatus.mediaWriteProtected
        }
        try smbPath.validate()

        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)

        switch name {
        case ClassicMacAttribute.finderInfo:
            guard value.count >= 32 else {
                logger.warning("FinderInfo too short: \(value.count) bytes")
                return
            }
            let finderInfo = FinderInfo(data: value)
            do {
                try await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: filename,
                    finderInfo: finderInfo
                )
            } catch let error as AFPError {
                throw AFPToSMBErrorMapper.map(error)
            }
            await appleDoubleHelper.invalidateCache(path: normalizedPath)
            directoryCache.invalidate(path: "\(volumeID):\(normalizedPath)")
        default:
            logger.debug("Unsupported extended attribute: \(name)")
        }
    }

    public func listExtendedAttributes(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> [String] {
        try smbPath.validate()
        if smbPath.isRoot {
            return []
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)
        let info: AFPFileInfo
        do {
            info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }

        var attrs: [String] = []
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
        try smbPath.validate()

        if streamName == ClassicMacAttribute.afpInfoStream {
            return try await readAfpInfoStream(path: smbPath, offset: offset, length: length, tree: tree)
        }

        guard streamName == ClassicMacAttribute.resourceForkStream ||
              streamName == ClassicMacAttribute.resourceForkStreamAlt else {
            throw NTStatus.objectNameNotFound
        }

        let (afpOffset, afpLength) = try validateAFP32BitRange(offset: offset, length: UInt64(length))
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)

        return try await withOpenFork(
            volumeID: volumeID,
            directoryID: dirID,
            filename: filename,
            resourceFork: true,
            accessMode: .read,
            flushOnClose: false
        ) { forkRef in
            try await client.read(
                forkRefNum: forkRef,
                offset: afpOffset,
                length: afpLength
            )
        }
    }

    /// Read AFP_AfpInfo stream - synthesize 60-byte metadata from FinderInfo
    private func readAfpInfoStream(
        path smbPath: SMBPath,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)
        let info: AFPFileInfo
        do {
            info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }

        let afpInfoStream = AFPInfoStream(
            fileID: UInt32(info.nodeID),
            finderInfo: info.finderInfo?.data
        )
        let afpInfo = afpInfoStream.serialize()

        guard offset < UInt64(afpInfo.count) else {
            return Data()
        }
        let start = Int(offset)
        let readLen = min(Int(clamping: length), afpInfo.count - start)
        return afpInfo.subdata(in: start..<(start + readLen))
    }

    public func writeStream(
        path smbPath: SMBPath,
        streamName: String,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        guard !readOnly else {
            throw NTStatus.mediaWriteProtected
        }
        try smbPath.validate()

        if streamName == ClassicMacAttribute.afpInfoStream {
            return try await writeAfpInfoStream(path: smbPath, offset: offset, data: data, tree: tree)
        }

        guard streamName == ClassicMacAttribute.resourceForkStream ||
              streamName == ClassicMacAttribute.resourceForkStreamAlt else {
            throw NTStatus.objectNameNotFound
        }

        _ = try validateAFP32BitRange(offset: offset, length: UInt64(data.count))
        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)

        let totalWritten = try await withOpenFork(
            volumeID: volumeID,
            directoryID: dirID,
            filename: filename,
            resourceFork: true,
            accessMode: .write,
            flushOnClose: true
        ) { forkRef in
            var currentOffset = offset
            let chunkSize = AFPConstants.writeChunkSize
            var written: UInt32 = 0
            var remainingData = data

            while !remainingData.isEmpty {
                let writeSize = min(chunkSize, remainingData.count)
                let chunk = remainingData.prefix(writeSize)
                let (chunkOffset, _) = try validateAFP32BitRange(offset: currentOffset, length: UInt64(writeSize))

                _ = try await client.write(
                    forkRefNum: forkRef,
                    offset: chunkOffset,
                    data: Data(chunk)
                )

                currentOffset += UInt64(writeSize)
                written += UInt32(writeSize)
                remainingData = remainingData.dropFirst(writeSize)
            }
            return written
        }

        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: "\(volumeID):\(normalizedPath)")
        return totalWritten
    }

    /// Write AFP_AfpInfo stream - parse 60-byte metadata and update FinderInfo
    private func writeAfpInfoStream(
        path smbPath: SMBPath,
        offset: UInt64,
        data: Data,
        tree: SMBTreeConnection
    ) async throws -> UInt32 {
        guard data.count > 0 else {
            return 0
        }
        guard offset <= 60 else {
            return UInt32(data.count)
        }

        let normalizedPath = smbPath.cacheKey
        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)

        var fullData: Data
        if offset > 0 || data.count < 60 {
            let info: AFPFileInfo
            do {
                info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            } catch let error as AFPError {
                throw AFPToSMBErrorMapper.map(error)
            }
            let currentStream = AFPInfoStream(
                fileID: UInt32(info.nodeID),
                finderInfo: info.finderInfo?.data
            )
            fullData = currentStream.serialize()
        } else {
            fullData = Data(count: 60)
        }

        let writeStart = Int(offset)
        let writeEnd = min(writeStart + data.count, 60)
        if writeStart < 60 {
            let rangeStart = fullData.startIndex + writeStart
            let rangeEnd = fullData.startIndex + writeEnd
            fullData.replaceSubrange(rangeStart..<rangeEnd, with: data.prefix(writeEnd - writeStart))
        }

        guard fullData.count >= 48 else {
            return UInt32(data.count)
        }

        let finderInfoData = fullData.subdata(in: 16..<48)
        let finderInfo = FinderInfo(data: finderInfoData)

        do {
            try await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                finderInfo: finderInfo
            )
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }

        await appleDoubleHelper.invalidateCache(path: normalizedPath)
        directoryCache.invalidate(path: "\(volumeID):\(normalizedPath)")
        return UInt32(data.count)
    }

    public func getStreamInfo(
        path smbPath: SMBPath,
        tree: SMBTreeConnection
    ) async throws -> [(name: String, size: UInt64)] {
        try smbPath.validate()
        if smbPath.isRoot {
            return []
        }

        let (volumeID, dirID, filename) = try await resolvePath(smbPath, tree: tree)
        let info: AFPFileInfo
        do {
            info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        } catch let error as AFPError {
            throw AFPToSMBErrorMapper.map(error)
        }
        return buildStreamInfo(from: info)
    }

    private nonisolated func buildStreamInfo(from info: AFPFileInfo) -> [(name: String, size: UInt64)] {
        var streams: [(name: String, size: UInt64)] = []
        streams.append((name: "::$DATA", size: UInt64(info.dataForkLength)))
        if info.resourceForkLength > 0 {
            streams.append((name: ":\(ClassicMacAttribute.resourceForkStream):$DATA", size: UInt64(info.resourceForkLength)))
        }
        streams.append((name: ":\(ClassicMacAttribute.afpInfoStream):$DATA", size: 60))
        return streams
    }

    // MARK: - Helpers

    /// Check if a path should be blocked (e.g., .DS_Store)
    private nonisolated func isBlockedPath(_ path: SMBPath) -> Bool {
        return path.filename.lowercased() == ".ds_store"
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
}
