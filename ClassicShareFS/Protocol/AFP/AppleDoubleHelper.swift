// AppleDoubleHelper.swift
// AFPProtocol
//
// Centralized AppleDouble handling for AFP-backed servers (SMB, WebDAV)
// Provides caching, resource fork reading, and AppleDouble synthesis/parsing

import Foundation
import Logging
import Shared
import Utilities

/// Helper actor for AppleDouble operations on AFP files
/// Handles caching, resource fork reading, and AppleDouble synthesis/parsing
public actor AppleDoubleHelper {
    private let client: AFPClient
    private let logger: Logger

    // Cache for built AppleDouble data
    private var cache: [String: CacheEntry] = [:]
    private let cacheTTL: TimeInterval

    private struct CacheEntry {
        let data: Data
        let timestamp: Date
        let resourceForkLength: Int64  // For invalidation detection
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

        // Check cache first
        if let cached = cache[cacheKey],
           Date().timeIntervalSince(cached.timestamp) < cacheTTL {
            logger.debug("AppleDouble cache HIT: \(cacheKey)")
            return cached.data
        }

        logger.debug("AppleDouble cache MISS: \(cacheKey)")

        // Get file info
        let info = try await client.getFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            path: filename
        )

        // Check if file has metadata worth synthesizing
        guard ClassicMacPath.hasMetadata(
            finderInfo: info.finderInfo?.data,
            resourceForkLength: info.resourceForkLength
        ) else {
            logger.debug("AppleDouble: file '\(filename)' has no metadata")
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

        // Cache result
        cache[cacheKey] = CacheEntry(
            data: appleDouble,
            timestamp: Date(),
            resourceForkLength: info.resourceForkLength
        )

        logger.debug("AppleDouble built: \(appleDouble.count) bytes for '\(filename)'")
        return appleDouble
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
        if createIfMissing {
            do {
                _ = try await client.getFileDirParams(
                    volumeID: volumeID,
                    directoryID: directoryID,
                    path: filename
                )
            } catch {
                // File doesn't exist, create it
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

        // Write resource fork if present
        if let resourceFork = parsed.resourceFork, !resourceFork.isEmpty {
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
        cache.removeValue(forKey: cacheKey)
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
        cache.removeValue(forKey: cacheKey)
    }

    /// Invalidate cache for a path string (convenience for backends)
    public func invalidateCache(path: String) {
        cache.removeValue(forKey: path)
    }

    /// Clear all cached data
    public func clearCache() {
        cache.removeAll()
    }

    // MARK: - Resource Fork Operations

    /// Read a resource fork in chunks
    /// - Parameters:
    ///   - volumeID: AFP volume ID
    ///   - directoryID: AFP directory ID
    ///   - filename: File name
    ///   - expectedLength: Expected length of the resource fork
    /// - Returns: The resource fork data
    public func readResourceFork(
        volumeID: UInt16,
        directoryID: UInt32,
        filename: String,
        expectedLength: Int64
    ) async throws -> Data {
        let forkRefNum = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: filename,
            resourceFork: true
        )

        defer {
            Task {
                try? await client.closeFork(forkRefNum)
            }
        }

        var data = Data()
        var offset: Int32 = 0
        let chunkSize = Int32(AFPConstants.readChunkSize)

        while offset < Int32(expectedLength) {
            let remaining = Int32(expectedLength) - offset
            let readSize = min(chunkSize, remaining)

            let chunk = try await client.read(
                forkRefNum: forkRefNum,
                offset: offset,
                length: readSize
            )

            if chunk.isEmpty {
                logger.warning("Resource fork read returned empty at offset \(offset)")
                break
            }

            data.append(chunk)
            offset += Int32(chunk.count)
        }

        logger.debug("Read resource fork: \(data.count) bytes (expected \(expectedLength))")
        return data
    }

    /// Write a resource fork in chunks
    /// - Parameters:
    ///   - volumeID: AFP volume ID
    ///   - directoryID: AFP directory ID
    ///   - filename: File name
    ///   - data: Resource fork data to write
    public func writeResourceFork(
        volumeID: UInt16,
        directoryID: UInt32,
        filename: String,
        data: Data
    ) async throws {
        let forkRefNum = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: filename,
            resourceFork: true
        )

        defer {
            Task {
                try? await client.closeFork(forkRefNum)
            }
        }

        var offset: Int32 = 0
        let chunkSize = AFPConstants.writeChunkSize

        while offset < Int32(data.count) {
            let remaining = Int(data.count) - Int(offset)
            let writeSize = min(chunkSize, remaining)
            let chunk = data.subdata(in: Int(offset)..<(Int(offset) + writeSize))

            let written = try await client.write(
                forkRefNum: forkRefNum,
                offset: offset,
                data: chunk
            )

            offset += written
        }

        logger.debug("Wrote resource fork: \(data.count) bytes")
    }

    // MARK: - Private Helpers

    private func makeCacheKey(volumeID: UInt16, directoryID: UInt32, filename: String) -> String {
        return "\(volumeID)/\(directoryID)/\(filename)"
    }
}

// MARK: - Errors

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
