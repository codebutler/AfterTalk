// DSStoreCache.swift
// ClassicShareFS
//
// In-memory cache for .DS_Store files
// Finder needs to read/write .DS_Store files, but we never create them on the remote AFP server.
// Instead, we store them entirely in memory, keyed by the parent directory's node ID.

import Foundation

/// Thread-safe in-memory cache for .DS_Store file data
/// Each directory gets its own .DS_Store entry, keyed by parent directory node ID
actor DSStoreCache {
    /// Key: parent directory node ID
    /// Value: .DS_Store file data
    private var cache: [UInt32: Data] = [:]

    /// Get cached .DS_Store data for a directory
    /// - Parameter parentNodeID: The directory's node ID
    /// - Returns: The cached data, or nil if not present
    func get(parentNodeID: UInt32) -> Data? {
        return cache[parentNodeID]
    }

    /// Store .DS_Store data for a directory
    /// - Parameters:
    ///   - parentNodeID: The directory's node ID
    ///   - data: The .DS_Store file data
    func set(parentNodeID: UInt32, data: Data) {
        cache[parentNodeID] = data
    }

    /// Remove .DS_Store data for a directory
    /// - Parameter parentNodeID: The directory's node ID
    func remove(parentNodeID: UInt32) {
        cache.removeValue(forKey: parentNodeID)
    }

    /// Clear all cached .DS_Store data
    /// Called on unmount or reconnect
    func clear() {
        cache.removeAll()
    }

    /// Check if a .DS_Store exists for a directory
    /// - Parameter parentNodeID: The directory's node ID
    /// - Returns: True if cached data exists
    func exists(parentNodeID: UInt32) -> Bool {
        return cache[parentNodeID] != nil
    }

    /// Get the size of cached .DS_Store data
    /// - Parameter parentNodeID: The directory's node ID
    /// - Returns: Size in bytes, or 0 if not present
    func size(parentNodeID: UInt32) -> Int {
        return cache[parentNodeID]?.count ?? 0
    }
}
