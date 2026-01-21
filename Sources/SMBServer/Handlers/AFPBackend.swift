// AFPBackend.swift
// SMBServer
//
// SMB backend that proxies to an AFP server
// Exposes AFP volumes via SMB for modern client access

import Foundation
import Logging
import AFPProtocol
import Utilities

/// SMB backend that proxies operations to an AFP server
/// Maps SMB file operations to AFP protocol commands
public actor AFPBackend: SMBBackend {
    private let logger = Logger(label: "com.classicshare.smb.afp")

    private let client: AFPClient
    private var isConnected = false

    /// Read-only mode: when true, write operations return access denied
    private let readOnly: Bool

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

    public init(client: AFPClient, readOnly: Bool = false) {
        self.client = client
        self.readOnly = readOnly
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
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: currentDirID, path: component)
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

    public func create(
        path: String,
        disposition: SMB2CreateDisposition,
        isDirectory: Bool,
        tree: SMBTreeConnection
    ) async throws -> SMBFileInfoResponse {
        // Normalize path
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        // Special case: root directory always exists
        if normalizedPath.isEmpty {
            return SMBFileInfoResponse(
                fileName: "",
                isDirectory: true,
                size: 0,
                createdAt: Date(),
                modifiedAt: Date()
            )
        }

        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)

        // Check if file/directory exists
        var fileExists = false
        var existingInfo: AFPFileInfo?

        do {
            existingInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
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
            return mapAFPToSMB(newInfo, path: normalizedPath)

        case .overwriteIf:  // FILE_OVERWRITE_IF - create or truncate
            if fileExists {
                try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
            }
            try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
            let newInfo = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            fileInfoCache[normalizedPath] = newInfo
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
        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)

        // Open data fork for reading
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: dirID,
            path: filename,
            resourceFork: false,
            accessMode: .read
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        // Read in chunks if needed (AFP has packet size limits)
        var data = Data()
        var currentOffset = offset
        var remaining = length
        let chunkSize: UInt32 = 4096

        while remaining > 0 {
            let requestSize = min(chunkSize, remaining)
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
        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)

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

        // Write in small chunks for Classic Mac compatibility
        var currentOffset = offset
        let chunkSize = 512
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
                createdAt: Date(),
                modifiedAt: Date()
            )
        }

        let (volumeID, dirID, filename) = try await resolvePath(normalizedPath)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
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

        // Get directory ID
        let volumeID = try getDefaultVolumeID()
        var dirID: UInt32 = 2  // Root

        if !normalizedPath.isEmpty {
            let (_, parentDirID, filename) = try await resolvePath(normalizedPath)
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

        // Enumerate directory
        let entries = try await client.enumerate(volumeID: volumeID, directoryID: dirID)

        // Build result list with . and ..
        var allEntries: [SMBDirectoryEntry] = []

        // Always add . and .. entries
        let now = Date()
        allEntries.append(SMBDirectoryEntry(
            fileName: ".",
            fileId: UInt64(dirID),
            isDirectory: true,
            size: 0,
            createdAt: now,
            modifiedAt: now
        ))
        allEntries.append(SMBDirectoryEntry(
            fileName: "..",
            fileId: 0,
            isDirectory: true,
            size: 0,
            createdAt: now,
            modifiedAt: now
        ))

        // Add actual entries
        for afpEntry in entries {
            // Skip hidden control characters in filenames
            let cleanName = sanitizeFilename(afpEntry.name)
            if cleanName.isEmpty { continue }

            // Pattern matching (basic * wildcard support)
            if pattern != "*" && !matchesPattern(cleanName, pattern: pattern) {
                continue
            }

            let entry = SMBDirectoryEntry(
                fileName: cleanName,
                fileId: UInt64(afpEntry.nodeID),
                isDirectory: afpEntry.isDirectory,
                size: UInt64(afpEntry.dataForkLength),
                createdAt: afpEntry.creationDate ?? Date(),
                modifiedAt: afpEntry.modificationDate ?? Date()
            )
            allEntries.append(entry)

            // Cache file info for later
            let entryPath = normalizedPath.isEmpty ? cleanName : "\(normalizedPath)/\(cleanName)"
            fileInfoCache[entryPath] = afpEntry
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

    // MARK: - Alternate Data Streams (Resource Fork)

    public func readStream(
        path: String,
        streamName: String,
        offset: UInt64,
        length: UInt32,
        tree: SMBTreeConnection
    ) async throws -> Data {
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
        let chunkSize: UInt32 = 4096

        while remaining > 0 {
            let requestSize = min(chunkSize, remaining)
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
        let chunkSize = 512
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

        return streams
    }

    // MARK: - Helpers

    private nonisolated func mapAFPToSMB(_ info: AFPFileInfo, path: String) -> SMBFileInfoResponse {
        return SMBFileInfoResponse(
            fileName: sanitizeFilename(info.name),
            isDirectory: info.isDirectory,
            size: UInt64(info.dataForkLength),
            createdAt: info.creationDate ?? Date(),
            modifiedAt: info.modificationDate ?? Date()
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
