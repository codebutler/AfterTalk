// AppleDoubleHelper.swift
// AFPProtocol
//
// Centralized AppleDouble handling for AFP-backed servers (SMB, WebDAV)
// Provides caching, resource fork reading, and AppleDouble synthesis/parsing

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import Logging
import Shared
import Utilities

/// Helper actor for AppleDouble operations on AFP files
/// Handles caching, resource fork reading, and AppleDouble synthesis/parsing
public actor AppleDoubleHelper {
    private let client: AFPClient
    private let logger: Logger

    // Cache for built AppleDouble data (nil data = negative cache for "no metadata")
    private var cache: [String: CacheEntry] = [:]
    private let cacheTTL: TimeInterval
    private let maxCacheEntries = 256
    private let maxCacheBytes = 16 * 1024 * 1024
    private var totalCachedBytes = 0

    private struct CacheEntry {
        let data: Data?              // nil = file has no metadata (negative cache)
        let timestamp: Date
        let modificationDate: Date   // For mtime-based invalidation
        let creationDate: Date       // For returning file info
        let resourceForkLength: Int64 // For calculating size without data
        let nodeID: UInt32           // AFP node ID for generating file IDs

        func isExpired(ttl: TimeInterval) -> Bool {
            Date().timeIntervalSince(timestamp) >= ttl
        }

        var appleDoubleSize: Int {
            AppleDouble.calculatedSize(finderInfoLength: 32, resourceForkLength: resourceForkLength)
        }
    }

    /// Initialize with an AFP client
    /// - Parameters:
    ///   - client: The AFP client to use for operations
    ///   - cacheTTL: How long to cache AppleDouble data (default 60 seconds)
    ///   - logger: Logger for debug output
    public init(client: AFPClient, cacheTTL: TimeInterval = 60, logger: Logger? = nil) {
        self.client = client
        self.cacheTTL = cacheTTL
        self.logger = logger ?? Logger(label: "AppleDoubleHelper")
    }

    // MARK: - Public API

    /// Read/synthesize an AppleDouble file for an AFP file
    /// - Parameters:
    ///   - volumeID: AFP volume ID
    ///   - directoryID: AFP directory ID
    ///   - filename: File name (not the ._ prefixed name)
    /// - Returns: The AppleDouble data, or nil if file has no metadata
    public func readAppleDouble(
        volumeID: UInt16,
        directoryID: UInt32,
        filename: String
    ) async throws -> Data? {
        let cacheKey = makeCacheKey(volumeID: volumeID, directoryID: directoryID, filename: filename)

        // Check cache - if within TTL, return immediately without any AFP call
        if let cached = cache[cacheKey], !cached.isExpired(ttl: cacheTTL) {
            logger.debug("AppleDouble cache HIT (fresh): \(cacheKey)")
            return cached.data
        }

        // Cache miss or TTL expired - fetch file info (single AFP call)
        let info = try await client.getFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            path: filename
        )
        let currentMtime = info.modificationDate ?? Date.distantPast

        // Check if we have a cached entry with matching mtime (even if TTL expired)
        if let cached = cache[cacheKey], currentMtime == cached.modificationDate {
            // File unchanged - refresh TTL and return cached data
            logger.debug("AppleDouble cache HIT (mtime valid): \(cacheKey)")
            storeCacheEntry(
                key: cacheKey,
                entry: CacheEntry(
                    data: cached.data,
                    timestamp: Date(),
                    modificationDate: cached.modificationDate,
                    creationDate: cached.creationDate,
                    resourceForkLength: cached.resourceForkLength,
                    nodeID: cached.nodeID
                )
            )
            return cached.data
        }

        // Cache miss or file changed - full rebuild
        if cache[cacheKey] != nil {
            logger.debug("AppleDouble cache STALE (mtime changed): \(cacheKey)")
        } else {
            logger.debug("AppleDouble cache MISS: \(cacheKey)")
        }

        // Check if file has metadata worth synthesizing
        guard ClassicMacPath.hasMetadata(
            finderInfo: info.finderInfo?.data,
            resourceForkLength: info.resourceForkLength
        ) else {
            // Cache negative result - file has no metadata
            logger.debug("AppleDouble: file '\(filename)' has no metadata (caching negative)")
            storeCacheEntry(
                key: cacheKey,
                entry: CacheEntry(
                    data: nil,
                    timestamp: Date(),
                    modificationDate: currentMtime,
                    creationDate: info.creationDate ?? Date.distantPast,
                    resourceForkLength: info.resourceForkLength,
                    nodeID: info.nodeID
                )
            )
            return nil
        }

        // Read resource fork if present
        var resourceForkData: Data? = nil
        if info.resourceForkLength > 0 {
            resourceForkData = try await readResourceFork(
                volumeID: volumeID,
                directoryID: directoryID,
                filename: filename,
                expectedLength: info.resourceForkLength
            )
        }

        // Build AppleDouble
        let appleDouble = AppleDouble.build(
            finderInfo: info.finderInfo?.data,
            resourceFork: resourceForkData
        )

        // Cache result (bounded)
        storeCacheEntry(
            key: cacheKey,
            entry: CacheEntry(
                data: appleDouble,
                timestamp: Date(),
                modificationDate: currentMtime,
                creationDate: info.creationDate ?? Date.distantPast,
                resourceForkLength: info.resourceForkLength,
                nodeID: info.nodeID
            )
        )

        logger.debug("AppleDouble built: \(appleDouble.count) bytes for '\(filename)'")
        return appleDouble
    }

    /// AppleDouble file info for CREATE operations
    public struct AppleDoubleFileInfo: Sendable {
        public let size: Int
        public let creationDate: Date
        public let modificationDate: Date
        public let nodeID: UInt32  // AFP node ID for generating file IDs
    }

    /// Get AppleDouble file info using cache (for CREATE operations)
    /// Returns nil if the file has no metadata (negative cache)
    /// - Parameters:
    ///   - volumeID: AFP volume ID
    ///   - directoryID: AFP directory ID
    ///   - filename: File name (not the ._ prefixed name)
    /// - Returns: AppleDouble file info, or nil if file has no metadata
    public func getAppleDoubleFileInfo(
        volumeID: UInt16,
        directoryID: UInt32,
        filename: String
    ) async throws -> AppleDoubleFileInfo? {
        let cacheKey = makeCacheKey(volumeID: volumeID, directoryID: directoryID, filename: filename)

        // Check cache - if within TTL, return info from cache
        if let cached = cache[cacheKey], !cached.isExpired(ttl: cacheTTL) {
            logger.debug("AppleDouble info cache HIT (fresh): \(cacheKey)")
            guard cached.data != nil else {
                // Negative cache - file has no metadata
                return nil
            }
            return AppleDoubleFileInfo(
                size: cached.appleDoubleSize,
                creationDate: cached.creationDate,
                modificationDate: cached.modificationDate,
                nodeID: cached.nodeID
            )
        }

        // Cache miss or expired - fetch file info
        let info = try await client.getFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            path: filename
        )
        let currentMtime = info.modificationDate ?? Date.distantPast
        let currentCtime = info.creationDate ?? Date.distantPast

        // Check if cached entry with matching mtime
        if let cached = cache[cacheKey], currentMtime == cached.modificationDate {
            logger.debug("AppleDouble info cache HIT (mtime valid): \(cacheKey)")
            // Refresh TTL
            storeCacheEntry(key: cacheKey, entry: CacheEntry(
                data: cached.data,
                timestamp: Date(),
                modificationDate: cached.modificationDate,
                creationDate: cached.creationDate,
                resourceForkLength: cached.resourceForkLength,
                nodeID: cached.nodeID
            ))
            guard cached.data != nil else {
                return nil
            }
            return AppleDoubleFileInfo(
                size: cached.appleDoubleSize,
                creationDate: cached.creationDate,
                modificationDate: cached.modificationDate,
                nodeID: cached.nodeID
            )
        }

        // Check if file has metadata
        guard ClassicMacPath.hasMetadata(
            finderInfo: info.finderInfo?.data,
            resourceForkLength: info.resourceForkLength
        ) else {
            // Cache negative result
            logger.debug("AppleDouble info: file '\(filename)' has no metadata (caching negative)")
            storeCacheEntry(key: cacheKey, entry: CacheEntry(
                data: nil,
                timestamp: Date(),
                modificationDate: currentMtime,
                creationDate: currentCtime,
                resourceForkLength: info.resourceForkLength,
                nodeID: info.nodeID
            ))
            return nil
        }

        // Has metadata - cache info and return (don't build full AppleDouble yet)
        let size = AppleDouble.calculatedSize(finderInfoLength: 32, resourceForkLength: info.resourceForkLength)
        logger.debug("AppleDouble info: '\(filename)' has metadata, size=\(size)")

        // Note: We don't have the full data yet, so don't cache it
        // The next readAppleDouble call will build and cache the full data
        // But we can return the info immediately
        return AppleDoubleFileInfo(
            size: size,
            creationDate: currentCtime,
            modificationDate: currentMtime,
            nodeID: info.nodeID
        )
    }

    /// Write an AppleDouble file to AFP (updates FinderInfo and resource fork)
    /// - Parameters:
    ///   - volumeID: AFP volume ID
    ///   - directoryID: AFP directory ID
    ///   - filename: File name (not the ._ prefixed name)
    ///   - data: The AppleDouble data to write
    ///   - createIfMissing: Create the file if it doesn't exist (default true)
    public func writeAppleDouble(
        volumeID: UInt16,
        directoryID: UInt32,
        filename: String,
        data: Data,
        createIfMissing: Bool = true
    ) async throws {
        // Parse AppleDouble
        guard let parsed = AppleDouble.parse(data) else {
            logger.warning("Invalid AppleDouble data for '\(filename)'")
            throw AppleDoubleError.invalidFormat
        }

        logger.debug("WriteAppleDouble for '\(filename)': finderInfo=\(parsed.finderInfo?.count ?? 0) bytes, resourceFork=\(parsed.resourceFork?.count ?? 0) bytes")

        // Create file if needed (macOS often sends AppleDouble before data fork)
        // ONLY create when getFileDirParams specifically reports objectNotFound/itemNotFound
        if createIfMissing {
            do {
                _ = try await client.getFileDirParams(
                    volumeID: volumeID,
                    directoryID: directoryID,
                    path: filename
                )
            } catch let error as AFPError where error.isNotFound {
                logger.info("Creating file '\(filename)' for AppleDouble write")
                try await client.createFile(
                    volumeID: volumeID,
                    directoryID: directoryID,
                    name: filename
                )
            }
        }

        // Update FinderInfo if present
        if let finderInfoData = parsed.finderInfo, finderInfoData.count >= 32 {
            let finderInfo = FinderInfo(data: finderInfoData)
            try await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: directoryID,
                path: filename,
                finderInfo: finderInfo
            )
            logger.debug("Updated FinderInfo for '\(filename)'")
        }

        // Write or clear resource fork whenever the AppleDouble contained a resource fork entry
        if let resourceFork = parsed.resourceFork {
            try await writeResourceFork(
                volumeID: volumeID,
                directoryID: directoryID,
                filename: filename,
                data: resourceFork
            )
            logger.debug("Wrote resource fork for '\(filename)': \(resourceFork.count) bytes")
        }

        // Invalidate cache
        let cacheKey = makeCacheKey(volumeID: volumeID, directoryID: directoryID, filename: filename)
        removeCacheEntry(forKey: cacheKey)
    }

    /// Calculate the expected AppleDouble size for a file
    /// - Parameters:
    ///   - finderInfo: FinderInfo data (32 bytes typically)
    ///   - resourceForkLength: Length of the resource fork
    /// - Returns: Expected size of the AppleDouble file
    public nonisolated func calculateSize(
        finderInfo: Data?,
        resourceForkLength: Int64
    ) -> Int {
        return AppleDouble.calculatedSize(
            finderInfoLength: finderInfo?.count ?? 32,
            resourceForkLength: resourceForkLength
        )
    }

    /// Check if a file has metadata that would produce a non-empty AppleDouble
    public nonisolated func hasMetadata(finderInfo: Data?, resourceForkLength: Int64) -> Bool {
        return ClassicMacPath.hasMetadata(finderInfo: finderInfo, resourceForkLength: resourceForkLength)
    }

    /// Invalidate cache for a specific file (call after writes)
    public func invalidateCache(volumeID: UInt16, directoryID: UInt32, filename: String) {
        let cacheKey = makeCacheKey(volumeID: volumeID, directoryID: directoryID, filename: filename)
        removeCacheEntry(forKey: cacheKey)
    }

    /// Invalidate cache for a path string (convenience for backends)
    /// Matches either an exact cache key or entries whose filename component matches the path's basename
    public func invalidateCache(path: String) {
        removeCacheEntry(forKey: path)
        let basename = path.split(separator: "/").last.map(String.init) ?? ""
        guard !basename.isEmpty else { return }
        let suffix = "/\(basename)"
        let matchingKeys = cache.keys.filter { $0.hasSuffix(suffix) }
        for key in matchingKeys {
            removeCacheEntry(forKey: key)
        }
    }

    /// Clear all cached data
    public func clearCache() {
        cache.removeAll()
        totalCachedBytes = 0
    }

    // MARK: - Resource Fork Operations

    /// Read a resource fork
    public func readResourceFork(
        volumeID: UInt16,
        directoryID: UInt32,
        filename: String,
        expectedLength: Int64
    ) async throws -> Data {
        guard expectedLength > 0 else { return Data() }
        guard let readLen = Int32(exactly: expectedLength) else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let forkRefNum = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: filename,
            resourceFork: true,
            accessMode: .readOnly
        )

        do {
            // AFPClient.read handles chunking internally for ATP transport limits
            let data = try await client.read(
                forkRefNum: forkRefNum,
                offset: 0,
                length: readLen
            )
            try? await client.closeFork(forkRefNum)
            logger.debug("Read resource fork: \(data.count) bytes (expected \(expectedLength))")
            return data
        } catch {
            try? await client.closeFork(forkRefNum)
            throw error
        }
    }

    /// Write (or truncate) a resource fork in chunks
    public func writeResourceFork(
        volumeID: UInt16,
        directoryID: UInt32,
        filename: String,
        data: Data
    ) async throws {
        guard let targetLength32 = Int32(exactly: data.count) else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let forkRefNum = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: filename,
            resourceFork: true,
            accessMode: .readWrite
        )

        do {
            var offset: Int32 = 0
            // Clamp FPWrite chunk size to the transport's single-request write quantum
            // (4,624 B = 8 × 578 B for ASP/EtherTalk per Inside AppleTalk, 2nd Ed., Ch. 11;
            // negotiated DSI serverQuantum for TCP) so Classic Mac servers never truncate a write.
            let chunkSize = max(1, min(AFPConstants.writeChunkSize, await client.maximumWriteSize))
            let base = data.startIndex

            while offset < targetLength32 {
                let remaining = data.count - Int(offset)
                let writeSize = min(chunkSize, remaining)
                let chunkStart = base + Int(offset)
                let chunk = Data(data[chunkStart..<(chunkStart + writeSize)])

                // FPWrite returns the NEW fork offset (not bytes written in this call)
                let newOffset = try await client.write(
                    forkRefNum: forkRefNum,
                    offset: offset,
                    data: chunk
                )

                guard newOffset > offset else {
                    throw AFPError.protocolError("Resource fork write made no forward progress at offset \(offset)")
                }
                offset = newOffset
            }

            // Always set exact fork length so replacing a larger resource fork truncates stale trailing bytes
            try await client.setForkParams(forkRefNum, length: Int64(data.count), resourceFork: true)
            try await client.flushFork(forkRefNum)
            try await client.closeFork(forkRefNum)
            logger.debug("Wrote resource fork: \(data.count) bytes")
        } catch {
            try? await client.closeFork(forkRefNum)
            throw error
        }
    }

    // MARK: - Private Helpers

    private func makeCacheKey(volumeID: UInt16, directoryID: UInt32, filename: String) -> String {
        return "\(volumeID)/\(directoryID)/\(filename)"
    }

    private func removeCacheEntry(forKey key: String) {
        if let removed = cache.removeValue(forKey: key) {
            totalCachedBytes = max(0, totalCachedBytes - (removed.data?.count ?? 0))
        }
    }

    private func storeCacheEntry(key: String, entry: CacheEntry) {
        let newBytes = entry.data?.count ?? 0
        // Do not cache single entries larger than half the total cache budget
        guard newBytes <= maxCacheBytes / 2 else {
            removeCacheEntry(forKey: key)
            return
        }
        removeCacheEntry(forKey: key)

        // Evict expired entries first if near limits
        if cache.count >= maxCacheEntries || totalCachedBytes + newBytes > maxCacheBytes {
            let expiredKeys = cache.compactMap { $0.value.isExpired(ttl: cacheTTL) ? $0.key : nil }
            for expired in expiredKeys {
                removeCacheEntry(forKey: expired)
            }
        }
        // Evict oldest entries until within count & memory limits
        while cache.count >= maxCacheEntries || (totalCachedBytes + newBytes > maxCacheBytes && !cache.isEmpty) {
            guard let oldest = cache.min(by: { $0.value.timestamp < $1.value.timestamp })?.key else { break }
            removeCacheEntry(forKey: oldest)
        }

        cache[key] = entry
        totalCachedBytes += newBytes
    }
}

// MARK: - Errors

/// Reasons an AppleDouble file cannot be read.
public enum AppleDoubleError: Error, LocalizedError {
    case invalidFormat
    case fileNotFound
    case noMetadata

    public var errorDescription: String? {
        switch self {
        case .invalidFormat:
            return "Invalid AppleDouble format"
        case .fileNotFound:
            return "File not found"
        case .noMetadata:
            return "File has no Classic Mac metadata"
        }
    }
}
