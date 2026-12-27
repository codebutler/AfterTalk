// AFPItemCache.swift
// AfterTalkFS
//
// Bounded, thread-safe in-memory cache for AFP items (files and directories)

import Foundation

/// Thread-safe, bounded cache for AFP items
final class AFPItemCache: @unchecked Sendable {
    static let maxEntries = 10_000

    private let lock = NSLock()

    private func withLock<T>(_ operation: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return operation()
    }

    private struct CachedItem {
        let item: AFPItem
        let cachedAt: Date
        let parentID: UInt32
        let name: String
    }

    private var byNodeID: [UInt32: CachedItem] = [:]
    private var byParentAndName: [CacheKey: UInt32] = [:]

    private struct CacheKey: Hashable {
        let parentID: UInt32
        let name: String

        init(parentID: UInt32, name: String) {
            self.parentID = parentID
            self.name = name.lowercased()
        }
    }

    // MARK: - Cache Operations

    func cache(_ item: AFPItem) {
        update(item)
    }

    func get(nodeID: UInt32) -> AFPItem? {
        withLock { byNodeID[nodeID]?.item }
    }

    func get(parentID: UInt32, name: String) -> AFPItem? {
        withLock {
            let key = CacheKey(parentID: parentID, name: name)
            guard let nodeID = byParentAndName[key] else {
                return nil
            }
            return byNodeID[nodeID]?.item
        }
    }

    func remove(nodeID: UInt32) {
        withLock {
            if let cached = byNodeID.removeValue(forKey: nodeID) {
                let key = CacheKey(parentID: cached.parentID, name: cached.name)
                if byParentAndName[key] == nodeID {
                    byParentAndName.removeValue(forKey: key)
                }
            }
        }
    }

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

    func clear() {
        withLock {
            byNodeID.removeAll()
            byParentAndName.removeAll()
        }
    }

    var count: Int {
        withLock { byNodeID.count }
    }

    func update(_ item: AFPItem) {
        let snapParent = item.parentDirectoryID
        let snapName = item.name
        withLock {
            if let existing = byNodeID[item.nodeID] {
                let oldKey = CacheKey(parentID: existing.parentID, name: existing.name)
                let newKey = CacheKey(parentID: snapParent, name: snapName)
                if oldKey != newKey, byParentAndName[oldKey] == item.nodeID {
                    byParentAndName.removeValue(forKey: oldKey)
                }
            } else if byNodeID.count >= Self.maxEntries {
                evictOldestLocked()
            }

            byNodeID[item.nodeID] = CachedItem(
                item: item,
                cachedAt: Date(),
                parentID: snapParent,
                name: snapName
            )
            let key = CacheKey(parentID: snapParent, name: snapName)
            byParentAndName[key] = item.nodeID
        }
    }

    private func evictOldestLocked() {
        // Evict ~10% of oldest entries (never evict root nodeID 2)
        let evictCount = max(1, Self.maxEntries / 10)
        let candidates = byNodeID
            .filter { $0.key != 2 }
            .sorted { $0.value.cachedAt < $1.value.cachedAt }
            .prefix(evictCount)
        for (nodeID, cached) in candidates {
            byNodeID.removeValue(forKey: nodeID)
            let key = CacheKey(parentID: cached.parentID, name: cached.name)
            if byParentAndName[key] == nodeID {
                byParentAndName.removeValue(forKey: key)
            }
        }
    }

    func isStale(_ nodeID: UInt32, maxAge: TimeInterval) -> Bool {
        withLock {
            guard let cached = byNodeID[nodeID] else { return true }
            return Date().timeIntervalSince(cached.cachedAt) > maxAge
        }
    }

    func invalidateStale(olderThan age: TimeInterval) {
        withLock {
            let now = Date()
            let staleNodeIDs = byNodeID
                .filter { $0.key != 2 && now.timeIntervalSince($0.value.cachedAt) > age }
                .map { $0.key }

            for nodeID in staleNodeIDs {
                if let cached = byNodeID.removeValue(forKey: nodeID) {
                    let key = CacheKey(parentID: cached.parentID, name: cached.name)
                    if byParentAndName[key] == nodeID {
                        byParentAndName.removeValue(forKey: key)
                    }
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

    func debugDump() -> String {
        withLock {
            var lines: [String] = ["AFPItemCache contents:"]
            for (nodeID, cached) in byNodeID.sorted(by: { $0.key < $1.key }) {
                let item = cached.item
                let type = item.isDirectory ? "D" : "F"
                let age = Date().timeIntervalSince(cached.cachedAt)
                lines.append("  [\(type)] \(nodeID): '\(cached.name)' (parent: \(cached.parentID), age: \(String(format: "%.1fs", age)))")
            }
            return lines.joined(separator: "\n")
        }
    }
}
