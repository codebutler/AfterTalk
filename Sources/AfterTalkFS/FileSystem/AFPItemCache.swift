// AFPItemCache.swift
// AfterTalkFS
//
// Bounded, thread-safe in-memory cache for AFP items (files and directories)

import Foundation
import AFPProtocol
import Utilities

/// Keeps what the server told about files and folders, up to a limit.
final class AFPItemCache: Sendable {
    static let maxEntries = 10_000

    /// An item, where it is, and when it was read.
    private struct CachedItem {
        let item: AFPItem
        let cachedAt: Date
        let parentID: UInt32
        let name: String
    }

    /// The exact name that the server has. A server on a disk that tells case apart can have `README` and
    /// `readme` in one folder. Where case does not matter, a name in other case is not found here, and the
    /// server is asked.
    private struct CacheKey: Hashable {
        let parentID: UInt32
        let name: String
    }

    /// The item FSKit holds for each node, also after the cache dropped it. Open forks are kept by node
    /// ID, so two items for one node would close or miss each other's.
    private struct WeakItem {
        weak var item: AFPItem?
    }

    private struct State {
        var byNodeID: [UInt32: CachedItem] = [:]
        var byParentAndName: [CacheKey: UInt32] = [:]
        var live: [UInt32: WeakItem] = [:]

        mutating func evictOldest() {
            // Evict ~10% of oldest entries (never evict root nodeID 2)
            let evictCount = max(1, AFPItemCache.maxEntries / 10)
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
    }

    private let state = Locked(State())

    // MARK: - Cache Operations

    /// The one item for the node `info` describes, brought up to date and cached. With `keepingLength`,
    /// the length the item has already is newer than the one in `info`.
    func item(for info: AFPFileInfo, volumeID: UInt16, keepingLength: Bool) -> AFPItem {
        let known = state.withLock { state -> AFPItem? in
            guard let item = state.live[info.nodeID]?.item, item.volumeID == volumeID,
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
        state.withLock { state in state.live[item.nodeID].map { $0.item === item } ?? true }
    }

    func cache(_ item: AFPItem) {
        update(item)
    }

    func get(nodeID: UInt32) -> AFPItem? {
        state.withLock { state in state.byNodeID[nodeID]?.item }
    }

    func get(parentID: UInt32, name: String) -> AFPItem? {
        state.withLock { state in
            let key = CacheKey(parentID: parentID, name: name)
            guard let nodeID = state.byParentAndName[key] else {
                return nil
            }
            return state.byNodeID[nodeID]?.item
        }
    }

    func remove(nodeID: UInt32) {
        state.withLock { state in
            if let cached = state.byNodeID.removeValue(forKey: nodeID) {
                let key = CacheKey(parentID: cached.parentID, name: cached.name)
                if state.byParentAndName[key] == nodeID {
                    state.byParentAndName.removeValue(forKey: key)
                }
            }
        }
    }

    func removeChildren(of parentID: UInt32) {
        state.withLock { state in
            let keysToRemove = state.byParentAndName.keys.filter { $0.parentID == parentID }
            for key in keysToRemove {
                if let nodeID = state.byParentAndName.removeValue(forKey: key) {
                    state.byNodeID.removeValue(forKey: nodeID)
                }
            }
        }
    }

    func clear() {
        state.withLock { state in
            state.byNodeID.removeAll()
            state.byParentAndName.removeAll()
            state.live.removeAll()
        }
    }

    var count: Int {
        state.withLock { state in state.byNodeID.count }
    }

    func update(_ item: AFPItem) {
        let snapParent = item.parentDirectoryID
        let snapName = item.name
        state.withLock { state in
            state.live[item.nodeID] = WeakItem(item: item)
            if state.live.count > 2 * Self.maxEntries, state.live.count > 2 * state.byNodeID.count {
                state.live = state.live.filter { $0.value.item != nil }
            }
            if let existing = state.byNodeID[item.nodeID] {
                let oldKey = CacheKey(parentID: existing.parentID, name: existing.name)
                let newKey = CacheKey(parentID: snapParent, name: snapName)
                if oldKey != newKey, state.byParentAndName[oldKey] == item.nodeID {
                    state.byParentAndName.removeValue(forKey: oldKey)
                }
            } else if state.byNodeID.count >= Self.maxEntries {
                state.evictOldest()
            }

            state.byNodeID[item.nodeID] = CachedItem(
                item: item,
                cachedAt: Date(),
                parentID: snapParent,
                name: snapName
            )
            let key = CacheKey(parentID: snapParent, name: snapName)
            state.byParentAndName[key] = item.nodeID
        }
    }

    func isStale(_ nodeID: UInt32, maxAge: TimeInterval) -> Bool {
        state.withLock { state in
            guard let cached = state.byNodeID[nodeID] else { return true }
            return Date().timeIntervalSince(cached.cachedAt) > maxAge
        }
    }
}

// MARK: - Debug Support

extension AFPItemCache: CustomStringConvertible {
    var description: String {
        state.withLock { state in "AFPItemCache(\(state.byNodeID.count) items)" }
    }
}
