// DSStoreCache.swift
// AfterTalkFS
//
// Bounded, atomic in-memory cache for .DS_Store files

import Foundation

/// Keeps the Finder's .DS_Store files in memory, so that they never reach the server.
actor DSStoreCache {
    static let maxEntries = 512
    static let maxEntryBytes = 4 * 1024 * 1024  // 4 MiB per .DS_Store

    /// The contents of one file, and when it was last used.
    private struct Entry {
        var data: Data
        var lastAccessed: Date
    }

    private var cache: [UInt32: Entry] = [:]

    func get(parentNodeID: UInt32) -> Data? {
        guard var entry = cache[parentNodeID] else { return nil }
        entry.lastAccessed = Date()
        cache[parentNodeID] = entry
        return entry.data
    }

    func set(parentNodeID: UInt32, data: Data) {
        let clamped = data.count > Self.maxEntryBytes ? Data(data.prefix(Self.maxEntryBytes)) : data
        evictIfNeeded(excluding: parentNodeID)
        cache[parentNodeID] = Entry(data: clamped, lastAccessed: Date())
    }

    /// Atomically write bytes at `offset` into a directory's .DS_Store entry.
    /// Returns the new total size, or `nil` if the write would exceed `maxEntryBytes`.
    func write(parentNodeID: UInt32, offset: Int, data: Data) -> Int? {
        guard offset >= 0 else { return nil }
        let (endOffset, overflow) = offset.addingReportingOverflow(data.count)
        guard !overflow, endOffset <= Self.maxEntryBytes else { return nil }

        var existing = cache[parentNodeID]?.data ?? Data()
        if endOffset > existing.count {
            existing.append(Data(count: endOffset - existing.count))
        }
        existing.replaceSubrange(offset..<endOffset, with: data)
        evictIfNeeded(excluding: parentNodeID)
        cache[parentNodeID] = Entry(data: existing, lastAccessed: Date())
        return existing.count
    }

    /// Atomically truncate/extend a directory's .DS_Store entry to `newSize`.
    func truncate(parentNodeID: UInt32, to newSize: Int) -> Int? {
        guard newSize >= 0, newSize <= Self.maxEntryBytes else { return nil }
        var existing = cache[parentNodeID]?.data ?? Data()
        if newSize < existing.count {
            existing = Data(existing.prefix(newSize))
        } else if newSize > existing.count {
            existing.append(Data(count: newSize - existing.count))
        }
        evictIfNeeded(excluding: parentNodeID)
        cache[parentNodeID] = Entry(data: existing, lastAccessed: Date())
        return existing.count
    }

    func remove(parentNodeID: UInt32) {
        cache.removeValue(forKey: parentNodeID)
    }

    func clear() {
        cache.removeAll()
    }

    func exists(parentNodeID: UInt32) -> Bool {
        cache[parentNodeID] != nil
    }

    func size(parentNodeID: UInt32) -> Int {
        cache[parentNodeID]?.data.count ?? 0
    }

    private func evictIfNeeded(excluding key: UInt32) {
        guard cache[key] == nil, cache.count >= Self.maxEntries else { return }
        if let oldest = cache.min(by: { $0.value.lastAccessed < $1.value.lastAccessed })?.key {
            cache.removeValue(forKey: oldest)
        }
    }
}
