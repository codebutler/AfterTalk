// AFPItemCache.swift
// ClassicShareFS
//
// In-memory cache for AFP items (files and directories)

import Foundation

/// Thread-safe cache for AFP items
/// Caches items by node ID and by parent+name for efficient lookup
final class AFPItemCache: @unchecked Sendable {
    private let lock = NSLock()

    /// Execute an operation while holding the lock
    private func withLock<T>(_ operation: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return operation()
    }

    // Wrapper struct to store items with timestamp
    private struct CachedItem {
        let item: AFPItem
        let cachedAt: Date
    }

    // Primary index: node ID -> cached item
    private var byNodeID: [UInt32: CachedItem] = [:]

    // Secondary index: parent ID + name -> node ID
    private var byParentAndName: [CacheKey: UInt32] = [:]

    private struct CacheKey: Hashable {
        let parentID: UInt32
        let name: String

        init(parentID: UInt32, name: String) {
            self.parentID = parentID
            // Case-insensitive for HFS compatibility
            self.name = name.lowercased()
        }
    }

    // MARK: - Cache Operations

    /// Cache an item
    func cache(_ item: AFPItem) {
        withLock {
            byNodeID[item.nodeID] = CachedItem(item: item, cachedAt: Date())

            let key = CacheKey(parentID: item.parentDirectoryID, name: item.name)
            byParentAndName[key] = item.nodeID
        }
    }

    /// Get item by node ID
    func get(nodeID: UInt32) -> AFPItem? {
        withLock { byNodeID[nodeID]?.item }
    }

    /// Get item by parent directory ID and name
    func get(parentID: UInt32, name: String) -> AFPItem? {
        withLock {
            let key = CacheKey(parentID: parentID, name: name)
            guard let nodeID = byParentAndName[key] else {
                return nil
            }
            return byNodeID[nodeID]?.item
        }
    }

    /// Remove item from cache by node ID
    func remove(nodeID: UInt32) {
        withLock {
            if let cached = byNodeID.removeValue(forKey: nodeID) {
                let key = CacheKey(parentID: cached.item.parentDirectoryID, name: cached.item.name)
                byParentAndName.removeValue(forKey: key)
            }
        }
    }

    /// Remove all items in a directory
    func removeChildren(of parentID: UInt32) {
        withLock {
            let keysToRemove = byParentAndName.keys.filter { $0.parentID == parentID }
            for key in keysToRemove {
                if let nodeID = byParentAndName.removeValue(forKey: key) {
                    byNodeID.removeValue(forKey: nodeID)
                }
            }
        }
    }

    /// Clear entire cache
    func clear() {
        withLock {
            byNodeID.removeAll()
            byParentAndName.removeAll()
        }
    }

    /// Number of cached items
    var count: Int {
        withLock { byNodeID.count }
    }

    /// Update an existing item (replaces if exists)
    func update(_ item: AFPItem) {
        withLock {
            // Remove old entry if name changed
            if let existing = byNodeID[item.nodeID], existing.item.name != item.name {
                let oldKey = CacheKey(parentID: existing.item.parentDirectoryID, name: existing.item.name)
                byParentAndName.removeValue(forKey: oldKey)
            }

            byNodeID[item.nodeID] = CachedItem(item: item, cachedAt: Date())

            let key = CacheKey(parentID: item.parentDirectoryID, name: item.name)
            byParentAndName[key] = item.nodeID
        }
    }

    /// Check if a cached item is stale (older than maxAge)
    func isStale(_ nodeID: UInt32, maxAge: TimeInterval) -> Bool {
        withLock {
            guard let cached = byNodeID[nodeID] else {
                // Not in cache means it's "stale" (needs to be fetched)
                return true
            }
            return Date().timeIntervalSince(cached.cachedAt) > maxAge
        }
    }

    /// Invalidate cache entries older than a certain time
    func invalidateStale(olderThan age: TimeInterval) {
        withLock {
            let now = Date()
            let staleNodeIDs = byNodeID.filter { now.timeIntervalSince($0.value.cachedAt) > age }.map { $0.key }

            for nodeID in staleNodeIDs {
                if let cached = byNodeID.removeValue(forKey: nodeID) {
                    let key = CacheKey(parentID: cached.item.parentDirectoryID, name: cached.item.name)
                    byParentAndName.removeValue(forKey: key)
                }
            }
        }
    }
}

// MARK: - Debug Support

extension AFPItemCache: CustomStringConvertible {
    var description: String {
        withLock { "AFPItemCache(\(byNodeID.count) items)" }
    }

    /// Debug: dump all cached items
    func debugDump() -> String {
        withLock {
            var lines: [String] = ["AFPItemCache contents:"]
            for (nodeID, cached) in byNodeID.sorted(by: { $0.key < $1.key }) {
                let item = cached.item
                let type = item.isDirectory ? "D" : "F"
                let age = Date().timeIntervalSince(cached.cachedAt)
                lines.append("  [\(type)] \(nodeID): '\(item.name)' (parent: \(item.parentDirectoryID), age: \(String(format: "%.1fs", age)))")
            }
            return lines.joined(separator: "\n")
        }
    }
}
