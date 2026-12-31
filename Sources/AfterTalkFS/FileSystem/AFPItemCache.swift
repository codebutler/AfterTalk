// AFPItemCache.swift
// AfterTalkFS
//
// Bounded, thread-safe in-memory cache for AFP items (files and directories)

import Foundation
import AFPProtocol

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

    /// The item FSKit holds for each node, also after the cache dropped it. Open forks are kept by node
    /// ID, so two items for one node would close or miss each other's.
    private struct WeakItem {
        weak var item: AFPItem?
    }
    private var live: [UInt32: WeakItem] = [:]

    // MARK: - Cache Operations

    /// The one item for the node `info` describes, brought up to date and cached. With `keepingLength`,
    /// the length the item has already is newer than the one in `info`.
    func item(for info: AFPFileInfo, volumeID: UInt16, keepingLength: Bool) -> AFPItem {
        let known = withLock { () -> AFPItem? in
            guard let item = live[info.nodeID]?.item, item.volumeID == volumeID,
                  item.isDirectory == info.isDirectory else { return nil }
            return item
        }
        let item: AFPItem
        if let known {
            known.update(from: info, keepingLength: keepingLength)
            known.place(name: info.name, parentDirectoryID: info.parentDirectoryID)
            item = known
        } else {
            item = AFPItem(info: info, volumeID: volumeID)
        }
        update(item)
        return item
    }

    /// Whether `item` is the one this volume hands out for its node now.
    func isCurrent(_ item: AFPItem) -> Bool {
        withLock { live[item.nodeID].map { $0.item === item } ?? true }
    }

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
            live.removeAll()
        }
    }

    var count: Int {
        withLock { byNodeID.count }
    }

    func update(_ item: AFPItem) {
        let snapParent = item.parentDirectoryID
        let snapName = item.name
        withLock {
            live[item.nodeID] = WeakItem(item: item)
            if live.count > 2 * Self.maxEntries, live.count > 2 * byNodeID.count {
                live = live.filter { $0.value.item != nil }
            }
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
