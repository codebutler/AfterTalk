// AFPItemCache.swift
// ClassicShareFS
//
// In-memory cache for AFP items (files and directories)

import Foundation

/// Thread-safe cache for AFP items
/// Caches items by node ID and by parent+name for efficient lookup
final class AFPItemCache: @unchecked Sendable {
    private let lock = NSLock()

    // Primary index: node ID -> item
    private var byNodeID: [UInt32: AFPItem] = [:]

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
        lock.lock()
        defer { lock.unlock() }

        byNodeID[item.nodeID] = item

        let key = CacheKey(parentID: item.parentDirectoryID, name: item.name)
        byParentAndName[key] = item.nodeID
    }

    /// Get item by node ID
    func get(nodeID: UInt32) -> AFPItem? {
        lock.lock()
        defer { lock.unlock() }

        return byNodeID[nodeID]
    }

    /// Get item by parent directory ID and name
    func get(parentID: UInt32, name: String) -> AFPItem? {
        lock.lock()
        defer { lock.unlock() }

        let key = CacheKey(parentID: parentID, name: name)
        guard let nodeID = byParentAndName[key] else {
            return nil
        }
        return byNodeID[nodeID]
    }

    /// Remove item from cache by node ID
    func remove(nodeID: UInt32) {
        lock.lock()
        defer { lock.unlock() }

        if let item = byNodeID.removeValue(forKey: nodeID) {
            let key = CacheKey(parentID: item.parentDirectoryID, name: item.name)
            byParentAndName.removeValue(forKey: key)
        }
    }

    /// Remove all items in a directory
    func removeChildren(of parentID: UInt32) {
        lock.lock()
        defer { lock.unlock() }

        let keysToRemove = byParentAndName.keys.filter { $0.parentID == parentID }
        for key in keysToRemove {
            if let nodeID = byParentAndName.removeValue(forKey: key) {
                byNodeID.removeValue(forKey: nodeID)
            }
        }
    }

    /// Clear entire cache
    func clear() {
        lock.lock()
        defer { lock.unlock() }

        byNodeID.removeAll()
        byParentAndName.removeAll()
    }

    /// Number of cached items
    var count: Int {
        lock.lock()
        defer { lock.unlock() }

        return byNodeID.count
    }

    /// Update an existing item (replaces if exists)
    func update(_ item: AFPItem) {
        lock.lock()
        defer { lock.unlock() }

        // Remove old entry if name changed
        if let existing = byNodeID[item.nodeID], existing.name != item.name {
            let oldKey = CacheKey(parentID: existing.parentDirectoryID, name: existing.name)
            byParentAndName.removeValue(forKey: oldKey)
        }

        byNodeID[item.nodeID] = item

        let key = CacheKey(parentID: item.parentDirectoryID, name: item.name)
        byParentAndName[key] = item.nodeID
    }

    /// Invalidate cache entries older than a certain time
    /// Note: This would require adding a timestamp to cached items
    func invalidateStale(olderThan age: TimeInterval) {
        // Simple implementation: just clear everything
        // A more sophisticated implementation would track access times
        clear()
    }
}

// MARK: - Debug Support

extension AFPItemCache: CustomStringConvertible {
    var description: String {
        lock.lock()
        defer { lock.unlock() }

        return "AFPItemCache(\(byNodeID.count) items)"
    }

    /// Debug: dump all cached items
    func debugDump() -> String {
        lock.lock()
        defer { lock.unlock() }

        var lines: [String] = ["AFPItemCache contents:"]
        for (nodeID, item) in byNodeID.sorted(by: { $0.key < $1.key }) {
            let type = item.isDirectory ? "D" : "F"
            lines.append("  [\(type)] \(nodeID): '\(item.name)' (parent: \(item.parentDirectoryID))")
        }
        return lines.joined(separator: "\n")
    }
}
